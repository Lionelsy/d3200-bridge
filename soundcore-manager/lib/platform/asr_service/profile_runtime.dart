part of '../asr_service.dart';

/// Profile (schema 2) runtime: persistence, transactions, credential lookup,
/// probe planning and UI-facing profile APIs.
extension AsrServiceProfiles on AsrService {
  bool get profilesEnabled =>
      _profileStore != null || _profileTransaction != null;

  AsrProfile? get activeProfile => _runtimeActiveProfile;

  bool get profilesLoaded => _profilesLoaded;
  AsrProfilesDocument get profilesDocument => _profilesDocument;
  bool get profilesBlocked => _profileBlocked;
  bool get profilesUnsupportedSchema => _profileUnsupportedSchema;
  bool get profilesCorrupt => _profileCorrupt;

  AsrProfileStore get _effectiveProfileStore =>
      _profileStore ?? AsrProfileStore();

  AsrProfileTransaction get _effectiveProfileTransaction =>
      _profileTransaction ??
      AsrProfileTransaction(
        profileStore: _effectiveProfileStore,
        journal: _saveJournal,
      );

  AsrProfile? get _runtimeActiveProfile {
    if (!_profilesLoaded || _profileUnsupportedSchema || _profileCorrupt) {
      return null;
    }
    final active = _profilesDocument.activeProfile;
    if (active != null) return active;
    if (_profileMigrationFallback) {
      return _profilesDocument.profileById(
        AsrProfileStoreLimits.legacyProfileId,
      );
    }
    return null;
  }

  bool _isLegacyMigrationProfile(AsrProfile profile) =>
      _profileMigrationFallback &&
      profile.id == AsrProfileStoreLimits.legacyProfileId;

  /// Loads the schema 2 document (including one-time legacy migration),
  /// recovers an interrupted v2 delete marker, and refreshes the in-memory
  /// runtime snapshot. Local-only: never sends network traffic.
  Future<AsrProfilesDocument> loadProfiles({bool publishHealth = true}) async {
    if (!profilesEnabled) return _profilesDocument;
    final document = await _loadProfilesDocument();
    _profilesLoaded = true;
    _profilesDocument = document;
    _profileUnsupportedSchema = document.unsupportedSchema;
    _profileCorrupt = document.corrupt;
    if (document.migratedLegacy) {
      // A freshly migrated legacy config stays visible to the legacy editor
      // even while its persisted activeProfileId is null (enabled=false).
      _profileMigrationFallback = true;
      final legacy = document.profileById(
        AsrProfileStoreLimits.legacyProfileId,
      );
      if (legacy != null) _lastProfileId ??= legacy.id;
    } else if (_profileMigrationFallback) {
      // Keep the fallback only for the document instance produced by the
      // migration; after a subsequent save/load the persisted active id rules.
      final legacy = document.profileById(
        AsrProfileStoreLimits.legacyProfileId,
      );
      if (legacy == null) _profileMigrationFallback = false;
    }
    final active = document.activeProfile;
    if (active != null) _lastProfileId = active.id;
    await _syncLegacySettingsFromProfiles(publishHealth: publishHealth);
    return document;
  }

  Future<AsrProfilesDocument> _loadProfilesDocument() async {
    AsrProfilesDocument document;
    try {
      document = await _effectiveProfileStore.load();
    } catch (error) {
      _log(
        '[ASR] profiles load failed: '
        '${redactAsrSecretText('$error', secret: _apiKey)}',
      );
      return AsrProfilesDocument(corrupt: true);
    }
    if (document.unsupportedSchema || document.corrupt) return document;
    AsrSecretSaveRecord? record;
    try {
      record = await _saveJournal.read();
    } catch (_) {
      _profileBlocked = true;
      return document;
    }
    if (record == null) {
      _profileBlocked = false;
      return document;
    }
    _saveJournalRecord = record;
    if (record.isV2 && record.isDelete && record.profileId != null) {
      final stores = await _secretStoresForProfileRecord(record.profileId!);
      final recovered = await _effectiveProfileTransaction.recoverPending(
        secretStoresByProfile: <String, List<AsrSecretBundleStore>>{
          record.profileId!: stores,
        },
      );
      if (recovered == AsrProfileTxResult.committed) {
        _profileBlocked = false;
        _saveJournalRecord = null;
        try {
          return await _effectiveProfileStore.load();
        } catch (_) {
          return document;
        }
      }
      _profileBlocked = recovered != AsrProfileTxResult.committed;
      return document;
    }
    _profileBlocked = true;
    return document;
  }

  Future<List<AsrSecretBundleStore>> _secretStoresForProfileRecord(
    String profileId,
  ) async {
    final existing = _profilesDocument.profileById(profileId);
    final stores = <AsrSecretBundleStore>[];
    final override = _profileSecretStoreOverride;
    if (override != null) {
      stores.add(override);
      return stores;
    }
    final ref = existing?.secretRef;
    final store = await _bundleStoreForRef(
      ref,
      profileId: profileId,
      forWrite: false,
    );
    if (store != null) stores.add(store);
    return stores;
  }

  /// Applies the active profile to the legacy [AsrSettings] snapshot so the
  /// existing service paths (health, switch, legacy editor) stay consistent.
  Future<void> _syncLegacySettingsFromProfiles({
    required bool publishHealth,
  }) async {
    final profile = _runtimeActiveProfile;
    if (profile == null) {
      final empty = const AsrSettings();
      if (empty != _settings || !_settingsLoaded) {
        _settings = empty;
        _settingsLoaded = true;
        _endpoint = null;
        _invalidateProfileCredentials();
        _resetTransportState();
      }
      if (publishHealth && !_started && !_shuttingDown) {
        _applyConfiguredHealth();
        if (_profileUnsupportedSchema || _profileCorrupt || _profileBlocked) {
          final l = AppL10n.current;
          final reason = _profileUnsupportedSchema
              ? l.settingsAsrProfileUnsupportedSchema
              : _profileCorrupt
              ? l.settingsAsrProfileCorrupt
              : _profileBlocked
              ? l.settingsAsrProfileBlocked
              : (_profilesDocument.profiles.isEmpty
                    ? l.asrHealthNotConfigured
                    : l.settingsAsrErrorNotConfigured);
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(reason);
        } else {
          _setHealth(AsrServiceHealth.unavailable);
          _setDetail(
            _profilesDocument.profiles.isEmpty
                ? AppL10n.current.asrHealthNotConfigured
                : AppL10n.current.settingsAsrErrorNotConfigured,
          );
        }
      }
      return;
    }
    var derived = _settingsFromProfile(
      profile,
      enabled: _profilesDocument.activeProfileId == profile.id,
    );
    // A migrated memory-backed legacy config has no persisted secretRef (the
    // key cannot survive a restart), but the legacy editor still needs its
    // explicit fallback hint. Read the untouched legacy file read-only.
    if (_isLegacyMigrationProfile(profile) && profile.secretRef == null) {
      try {
        final legacy = await _settingsLoader();
        if (legacy.apiKeyRef == AsrSettings.apiKeyRefMemory) {
          derived = derived.copyWith(apiKeyRef: AsrSettings.apiKeyRefMemory);
        }
      } catch (_) {}
    }
    final changed = derived != _settings;
    _settings = derived;
    _settingsLoaded = true;
    _endpoint = AsrEndpoint.tryParse(derived.baseUrl);
    if (changed) {
      _invalidateProfileCredentials();
      _resetTransportState();
    }
    await _refreshPendingMarkerState();
    if (publishHealth && !_started && !_shuttingDown) {
      _applyConfiguredHealth();
    }
  }

  Future<void> _refreshPendingMarkerState() async {
    AsrSecretSaveRecord? record;
    try {
      record = await _saveJournal.read();
    } catch (_) {
      record = const AsrSecretSaveRecord(op: AsrSecretSaveRecord.opWrite);
    }
    _saveJournalRecord = record;
    if (record != null && record.isV2) {
      _profileBlocked = true;
      _secretSavePending = true;
    } else if (record != null) {
      // Legacy v1 marker: existing legacy behavior keeps preparation blocked.
      _secretSavePending = true;
    } else {
      _secretSavePending = false;
      if (!_profileBlocked) _profileBlocked = false;
    }
  }

  AsrSettings _settingsFromProfile(
    AsrProfile profile, {
    required bool enabled,
  }) {
    final isInference = profile.provider == AsrProviderIds.inference;
    final baseUrl = profile.baseUrl.trim().isNotEmpty
        ? profile.baseUrl
        : isInference
        ? AsrInferenceAdapter.defaultBaseUrl
        : profile.provider == AsrProviderIds.openAi
        ? AsrOpenAiAdapter.defaultBaseUrl
        : '';
    final mode = isInference ? AsrMode.batch : profile.mode;
    final apiKeyRef = switch (AsrSecretRefs.parseScoped(profile.secretRef)) {
      final parsed? => switch (parsed.backend) {
        'keychain' => AsrSettings.apiKeyRefKeychain,
        AsrSettings.apiKeyRefFile => AsrSettings.apiKeyRefFile,
        AsrSettings.apiKeyRefMemory => AsrSettings.apiKeyRefMemory,
        _ => null,
      },
      null => switch (profile.secretRef) {
        AsrSecretRefs.legacyKeychain => AsrSettings.apiKeyRefKeychain,
        AsrSecretRefs.legacyFile => AsrSettings.apiKeyRefFile,
        _ => null,
      },
    };
    return AsrSettings(
      enabled: enabled,
      baseUrl: baseUrl,
      model: profile.model,
      language: profile.language,
      mode: mode,
      protocol: isInference ? AsrApiProtocol.inference : AsrApiProtocol.openAi,
      chunkSeconds: profile.chunkSeconds,
      timeoutMs: profile.timeoutMs,
      apiKeyRef: apiKeyRef,
    );
  }

  void _invalidateProfileCredentials() {
    _profileSecretCacheKey = null;
    _profileSecretCache = null;
    _profileSecretCacheError = null;
    _apiKey = null;
    _apiKeyLoaded = false;
    _apiKeyError = null;
    _transportPrepared = false;
  }

  void _resetTransportState() {
    _transportPrepared = false;
    _transport = _Transport.none;
    _autoDowngradeToBatch = false;
    _transportNote = null;
  }

  /// Resolves the store for one profile's scoped or legacy secret reference.
  Future<AsrSecretBundleStore?> _bundleStoreForRef(
    String? ref, {
    required String profileId,
    required bool forWrite,
  }) async {
    final override = _profileSecretStoreOverride;
    if (override != null) return override;
    final parsed = AsrSecretRefs.parseScoped(ref);
    if (parsed == null) return null;
    return switch (parsed.backend) {
      'keychain' => KeychainAsrSecretBundleStore(
        profileId: parsed.profileId,
        channel: _keychainChannel,
        probeTimeout: _keychainProbeTimeout,
      ),
      AsrSettings.apiKeyRefFile => FileAsrSecretBundleStore(
        profileId: parsed.profileId,
      ),
      AsrSettings.apiKeyRefMemory => _profileMemoryStores.putIfAbsent(
        parsed.profileId,
        MemoryAsrSecretBundleStore.new,
      ),
      _ => null,
    };
  }

  /// Reads a profile's credential bundle without any network traffic.
  ///
  /// Legacy refs (`legacy-keychain`, `legacy-file0600`) read the read-only
  /// pre-profile backend; scoped refs never trigger legacy migration.
  Future<({AsrSecretBundle bundle, String? error})> _readBundleForProfile(
    AsrProfile profile, {
    bool useCache = false,
  }) async {
    final cacheKey = '${profile.id}|${profile.secretRef ?? ''}';
    if (useCache &&
        _profileSecretCacheKey == cacheKey &&
        (_profileSecretCache != null || _profileSecretCacheError != null)) {
      return (
        bundle: _profileSecretCache ?? AsrSecretBundle.empty,
        error: _profileSecretCacheError,
      );
    }
    final l = AppL10n.current;
    final ref = profile.secretRef;
    if (ref == null || ref.isEmpty) {
      final empty = AsrSecretBundle.empty;
      if (useCache) {
        _profileSecretCacheKey = cacheKey;
        _profileSecretCache = empty;
        _profileSecretCacheError = null;
      }
      return (bundle: empty, error: null);
    }
    AsrSecretBundle? bundle;
    String? error;
    try {
      if (AsrSecretRefs.isLegacy(ref)) {
        final backendRef = ref == AsrSecretRefs.legacyKeychain
            ? AsrSettings.apiKeyRefKeychain
            : AsrSettings.apiKeyRefFile;
        if (_secretStoreOverride != null) {
          final raw = await _secretStoreOverride.read();
          if (raw != null && raw.isNotEmpty) {
            bundle = AsrSecretBundle(apiKey: raw.trim());
          }
        } else {
          final store = storeForSecretRef(
            backendRef,
            keychainChannel: _keychainChannel,
            probeTimeout: _keychainProbeTimeout,
            fileStore: _fileStore,
            memoryStore: _memoryStore,
          );
          if (store == null) {
            error = l.asrSecretUnsupportedBackendSettings(backendRef);
          } else {
            final raw = await store.read();
            if (raw != null && raw.isNotEmpty) {
              bundle = AsrSecretBundle(apiKey: raw.trim());
            } else if (!AsrSecretRefs.isLegacy(profile.secretRef)) {
              error = l.asrSecretUnavailable(store.backend.label);
            }
          }
        }
      } else {
        final parsed = AsrSecretRefs.parseScoped(ref);
        if (parsed == null) {
          error = l.asrSecretUnsupportedBackendSettings(ref);
        } else {
          final store = await _bundleStoreForRef(
            ref,
            profileId: parsed.profileId,
            forWrite: false,
          );
          if (store == null) {
            error = l.asrSecretUnsupportedBackendSettings(ref);
          } else {
            bundle = await store.read();
            if (bundle != null && !bundle.isValid) {
              error = l.settingsAsrProfileInvalidSecret;
              bundle = null;
            } else {
              // Missing secret is represented as an empty bundle; callers
              // decide whether that is allowed by the provider schema or a
              // "credentials missing" state.
              bundle ??= AsrSecretBundle.empty;
            }
          }
        }
      }
    } catch (err) {
      error = l.settingsAsrProfileSecretUnconfirmed;
      _log(
        '[ASR] profile secret read failed: '
        '${redactAsrSecretText('$err', secret: _apiKey)}',
      );
    }
    final resolved = bundle ?? AsrSecretBundle.empty;
    if (useCache) {
      _profileSecretCacheKey = cacheKey;
      _profileSecretCache = resolved;
      _profileSecretCacheError = error;
    }
    return (bundle: resolved, error: error);
  }

  Future<AsrSecretBundle?> readProfileSecretBundle(AsrProfile profile) async {
    final result = await _readBundleForProfile(profile);
    return result.error == null ? result.bundle : null;
  }

  Future<AsrProfileCredentialStatus> profileCredentialStatus(
    AsrProfile profile,
  ) async {
    if (_profileBlocked) return AsrProfileCredentialStatus.unconfirmed;
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter == null) return AsrProfileCredentialStatus.missing;
    final result = await _readBundleForProfile(profile);
    if (result.error != null) return AsrProfileCredentialStatus.unconfirmed;
    return adapter.secretSchema.isComplete(profile, result.bundle)
        ? AsrProfileCredentialStatus.complete
        : AsrProfileCredentialStatus.missing;
  }

  Future<bool> profileHasRequiredCredentials(AsrProfile profile) async =>
      await profileCredentialStatus(profile) ==
      AsrProfileCredentialStatus.complete;

  Future<AsrTranscriptionTestResult> testProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool persistVerification = false,
  }) async {
    final l = AppL10n.current;
    if (_testing) {
      return AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.busy,
        message: l.asrTestBusy,
      );
    }
    _testing = true;
    try {
      final adapter = AsrProviderRegistry.byId(profile.provider);
      if (adapter == null) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.invalidUrl,
          message: l.settingsAsrErrorNotConfigured,
        );
      }
      var resolved = await _readBundleForProfile(profile);
      if (secretFields != null) {
        final current = resolved.bundle;
        resolved = (
          bundle: AsrSecretBundle(
            apiKey: secretFields.apiKey.isNotEmpty
                ? secretFields.apiKey
                : current.apiKey,
            appId: secretFields.appId.isNotEmpty
                ? secretFields.appId
                : current.appId,
            apiSecret: secretFields.apiSecret.isNotEmpty
                ? secretFields.apiSecret
                : current.apiSecret,
            accessToken: secretFields.accessToken.isNotEmpty
                ? secretFields.accessToken
                : current.accessToken,
          ),
          error: null,
        );
      }
      if (!resolved.bundle.isValid) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.keyUnavailable,
          message: l.settingsAsrProfileInvalidSecret,
        );
      }
      if (!adapter.secretSchema.isComplete(profile, resolved.bundle)) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.keyUnavailable,
          message: l.settingsAsrProfileCredentialMissing,
        );
      }
      final timeoutMs = profile.timeoutMs.clamp(
        AsrSettings.minTimeoutMs,
        AsrSettings.maxTimeoutMs,
      );
      final wav = buildWav16k(buildAsrTestPcm16k());
      String text;
      if (profile.provider == AsrProviderIds.xfyunLfasr) {
        final lfasr =
            AsrProviderRegistry.requireAdapter(profile.provider) as dynamic;
        final result = await lfasr.transcribeFile(
          profile,
          resolved.bundle,
          wav,
          client: _httpClient,
          pollInterval: const Duration(milliseconds: 200),
          maxPollCount: 5,
        );
        text = result.text as String;
      } else if (adapter.capabilities.supportsStream) {
        final pcm = AsrDownsampler48to16().process(
          _upsampleTestPcm16To48k(buildAsrTestPcm16k()),
        );
        text = await _runStreamTest(
          profile,
          adapter,
          resolved.bundle,
          pcm,
          Duration(milliseconds: timeoutMs),
        );
      } else if (adapter.capabilities.supportsBatch) {
        final request = adapter.buildBatch(
          profile,
          resolved.bundle,
          wav16k: wav,
        );
        final result = await _httpClient.send(
          request,
          timeout: Duration(milliseconds: timeoutMs),
        );
        text = adapter.parseBatchResponse(
          result.statusCode,
          result.headers,
          result.text,
        );
      } else {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.invalidUrl,
          message: l.settingsAsrErrorNotConfigured,
        );
      }
      final mapped = AsrService._mapTranscriptionTestText(text);
      if (mapped.isSuccess && persistVerification) {
        await markProfileVerified(profile.id);
      }
      return mapped;
    } on AsrProviderException catch (error) {
      return _mapProviderTestError(error.error);
    } on AsrTransportException catch (error) {
      return AsrService._mapTranscriptionTestError(
        error,
        timeoutMs: profile.timeoutMs,
      );
    } catch (error) {
      final safe = redactAsrSecretText(
        '$error',
        secrets: secretFields?.values ?? const <String>[],
      );
      _log('[ASR] profile test failed: $safe');
      return AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.network,
        message: l.settingsAsrProfileTestFailed(_safeTestError(safe)),
      );
    } finally {
      _testing = false;
    }
  }

  Uint8List _upsampleTestPcm16To48k(List<int> pcm16k) {
    // Nearest-neighbor 3x is enough for a 1.5 s synthetic tone; the service
    // downsamples it back to 16 kHz for cloud providers expecting PCM16.
    final out = Uint8List(pcm16k.length * 3);
    var j = 0;
    for (var i = 0; i + 1 < pcm16k.length; i += 2) {
      for (var k = 0; k < 3; k++) {
        out[j++] = pcm16k[i];
        out[j++] = pcm16k[i + 1];
      }
    }
    return Uint8List.sublistView(out, 0, j);
  }

  Future<String> _runStreamTest(
    AsrProfile profile,
    AsrProviderAdapter adapter,
    AsrSecretBundle bundle,
    Uint8List pcm16k,
    Duration timeout,
  ) async {
    final completer = Completer<String>();
    final session = adapter.openStream(
      profile,
      bundle,
      AsrStreamOutput(
        onFinal: (text) {
          if (!completer.isCompleted) completer.complete(text);
        },
        onError: (error) {
          if (!completer.isCompleted) {
            completer.completeError(AsrProviderException(error));
          }
        },
      ),
    );
    final sub = session.events.listen((event) {
      if (event.type == AsrStreamEventType.finalText) {
        if (!completer.isCompleted) completer.complete(event.text ?? '');
      } else if (event.type == AsrStreamEventType.error &&
          event.error != null) {
        if (!completer.isCompleted) {
          completer.completeError(AsrProviderException(event.error!));
        }
      }
    });
    try {
      const chunk = 3200;
      for (var i = 0; i < pcm16k.length; i += chunk) {
        final end = (i + chunk < pcm16k.length) ? i + chunk : pcm16k.length;
        session.sendPcm16(Uint8List.sublistView(pcm16k, i, end));
      }
      await session.close();
      return await completer.future.timeout(timeout);
    } finally {
      await sub.cancel();
    }
  }

  AsrTranscriptionTestResult _mapProviderTestError(AsrProviderError error) {
    final l = AppL10n.current;
    final message = _renderAsrErrorKey(error.userMessageKey);
    final kind = switch (error.kind) {
      AsrProviderErrorKind.auth => AsrTranscriptionTestKind.authFailed,
      AsrProviderErrorKind.quota => AsrTranscriptionTestKind.httpFailure,
      AsrProviderErrorKind.network => AsrTranscriptionTestKind.network,
      AsrProviderErrorKind.timeout => AsrTranscriptionTestKind.timeout,
      _ => AsrTranscriptionTestKind.httpFailure,
    };
    return AsrTranscriptionTestResult(
      kind: kind,
      statusCode: error.httpStatus,
      message: message.isEmpty ? l.settingsAsrErrorUnknown : message,
    );
  }

  String _renderAsrErrorKey(String key) {
    final l = AppL10n.current;
    return switch (key) {
      AsrErrorKeys.auth => l.settingsAsrErrorAuth,
      AsrErrorKeys.notEnabled => l.settingsAsrErrorNotEnabled,
      AsrErrorKeys.quota => l.settingsAsrErrorQuota,
      AsrErrorKeys.invalidRequest => l.settingsAsrErrorInvalidRequest,
      AsrErrorKeys.network => l.settingsAsrErrorNetwork,
      AsrErrorKeys.timeout => l.settingsAsrErrorTimeout,
      AsrErrorKeys.server => l.settingsAsrErrorServer,
      AsrErrorKeys.emptyAudio => l.settingsAsrErrorEmptyAudio,
      AsrErrorKeys.unknown => l.settingsAsrErrorUnknown,
      AsrErrorKeys.clockSkew => l.settingsAsrErrorClockSkew,
      AsrErrorKeys.invalidAudioFormat => l.settingsAsrErrorInvalidAudio,
      AsrErrorKeys.keepAudioContinuous => l.settingsAsrErrorKeepAudio,
      AsrErrorKeys.audioTooLong => l.settingsAsrErrorAudioTooLong,
      AsrErrorKeys.audioTooShort => l.settingsAsrErrorAudioTooShort,
      AsrErrorKeys.idleTimeout => l.settingsAsrErrorIdleTimeout,
      AsrErrorKeys.chunkTooLarge => l.settingsAsrErrorChunkTooLarge,
      AsrErrorKeys.providerNotConfigured => l.settingsAsrErrorNotConfigured,
      _ => l.settingsAsrErrorUnknown,
    };
  }

  String _safeTestError(String raw) {
    final clean = raw.replaceAll(RegExp(r'[\u0000-\u001F\u007F]+'), ' ').trim();
    return clean.length > 160 ? '${clean.substring(0, 160)}…' : clean;
  }

  /// Switches the active profile (null = Off). Writes only `activeProfileId`:
  /// no network requests, no probe and no legacy settings rewrite.
  Future<bool> setActiveProfile(String? profileId) async {
    if (!profilesEnabled) return false;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (_profileUnsupportedSchema || _profileCorrupt) return false;
    if (profileId != null && _profilesDocument.profileById(profileId) == null) {
      return false;
    }
    final next = _profilesDocument.copyWith(
      activeProfileId: profileId,
      clearActiveProfileId: profileId == null,
    );
    final saved = await _effectiveProfileStore.save(next);
    if (!saved) return false;
    _profilesDocument = next;
    // An explicit Hub selection (including Off) settles the one-time legacy
    // fallback: the persisted activeProfileId is now authoritative.
    _profileMigrationFallback = false;
    if (profileId != null) _lastProfileId = profileId;
    _profileBlocked = false;
    _invalidateProfileCredentials();
    _resetTransportState();
    if (_started) {
      // Switching away from a running profile must not keep old audio
      // sessions alive, and it must not open a network connection for the new
      // profile. Drop to stopped until the next explicit enable/start.
      final sessions = _sessions.values.toList(growable: false);
      _sessions.clear();
      _fileIds.clear();
      _pending.clear();
      _started = false;
      for (final session in sessions) {
        unawaited(session.abort());
      }
    }
    await _syncLegacySettingsFromProfiles(publishHealth: false);
    _applyConfiguredHealth();
    if (_runtimeActiveProfile == null) {
      _setHealth(AsrServiceHealth.unavailable);
      _setDetail(
        _profilesDocument.profiles.isEmpty
            ? AppL10n.current.asrHealthNotConfigured
            : AppL10n.current.settingsAsrErrorNotConfigured,
      );
    }
    return true;
  }

  /// Saves/updates one profile and its optional credential bundle through the
  /// journaled transaction (mark -> config -> secret -> clear).
  Future<AsrProfileSaveResult> saveProfile({
    required AsrProfile profile,
    AsrSecretBundle? secretFields,
    bool clearSecret = false,
    bool keepExistingSecret = true,
  }) async {
    if (!profilesEnabled) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: AppL10n.current.settingsAsrErrorUnknown,
        document: _profilesDocument,
      );
    }
    final l = AppL10n.current;
    if (!AsrSecretRefs.isValidProfileId(profile.id)) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidProfile,
        message: l.settingsAsrProfileInvalidId,
        document: _profilesDocument,
      );
    }
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (_profileUnsupportedSchema) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.unsupportedSchema,
        message: l.settingsAsrProfileUnsupportedSchema,
        document: _profilesDocument,
        profile: profile,
      );
    }
    if (_profileCorrupt) {
      // The store backs up the corrupt file before replacing it; log only.
      _log('[ASR] saving over a corrupt profiles file (backup preserved)');
    }
    if (_profileBlocked) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.blocked,
        message: l.settingsAsrProfileBlocked,
        document: _profilesDocument,
        profile: profile,
      );
    }
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter == null) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidProfile,
        message: l.settingsAsrErrorNotConfigured,
        document: _profilesDocument,
        profile: profile,
      );
    }
    final existing = _profilesDocument.profileById(profile.id);
    final incoming = secretFields ?? AsrSecretBundle.empty;
    if (!incoming.isValid) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidCredentials,
        message: l.settingsAsrProfileInvalidSecret,
        document: _profilesDocument,
        profile: profile,
      );
    }
    var bundle = incoming;
    var writeBundle = incoming.isNotEmpty;
    if (writeBundle && !clearSecret && keepExistingSecret && existing != null) {
      final current = await _readBundleForProfile(existing);
      if (current.error == null) {
        bundle = AsrSecretBundle(
          apiKey: incoming.apiKey.isNotEmpty
              ? incoming.apiKey
              : current.bundle.apiKey,
          appId: incoming.appId.isNotEmpty
              ? incoming.appId
              : current.bundle.appId,
          apiSecret: incoming.apiSecret.isNotEmpty
              ? incoming.apiSecret
              : current.bundle.apiSecret,
          accessToken: incoming.accessToken.isNotEmpty
              ? incoming.accessToken
              : current.bundle.accessToken,
        );
        writeBundle = bundle != current.bundle;
      }
    }
    if (clearSecret) {
      // Clearing replaces the old bundle: when new fields are supplied only
      // those fields are stored; an empty incoming bundle clears everything.
      bundle = incoming;
      writeBundle = incoming.isNotEmpty;
    }
    if (writeBundle && !bundle.isValid) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidCredentials,
        message: l.settingsAsrProfileInvalidSecret,
        document: _profilesDocument,
        profile: profile,
      );
    }
    var updated = profile;
    AsrSecretBundleStore? store = _profileSecretStoreOverride;
    if (writeBundle) {
      if (updated.secretRef == null ||
          AsrSecretRefs.isLegacy(updated.secretRef) ||
          AsrSecretRefs.parseScoped(updated.secretRef) == null) {
        final reusable = existing?.secretRef;
        if (reusable != null &&
            !AsrSecretRefs.isLegacy(reusable) &&
            AsrSecretRefs.parseScoped(reusable) != null) {
          updated = updated.copyWith(secretRef: reusable);
        } else {
          store = await resolveAsrSecretBundleStore(
            profileId: updated.id,
            override: _profileSecretStoreOverride,
            keychainChannel: _keychainChannel,
            probeTimeout: _keychainProbeTimeout,
            memoryStore: _profileMemoryStores.putIfAbsent(
              updated.id,
              MemoryAsrSecretBundleStore.new,
            ),
          );
          updated = updated.copyWith(
            secretRef: _scopedRefForBackend(updated.id, store.backend),
          );
        }
      }
      if (store == null) {
        final ref = updated.secretRef;
        final parsed = AsrSecretRefs.parseScoped(ref);
        if (parsed == null) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.configFailed,
            message: l.settingsAsrProfileSecretSaveFailed,
            document: _profilesDocument,
            profile: updated,
          );
        }
        store = await _bundleStoreForRef(
          ref,
          profileId: parsed.profileId,
          forWrite: true,
        );
      }
      if (store == null) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: l.settingsAsrProfileSecretSaveFailed,
          document: _profilesDocument,
          profile: updated,
        );
      }
      if (bundle.isEmpty) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.missingCredentials,
          message: l.settingsAsrProfileCredentialMissing,
          document: _profilesDocument,
          profile: updated,
        );
      }
      if (!adapter.secretSchema.isComplete(updated, bundle)) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.missingCredentials,
          message: l.settingsAsrProfileCredentialMissing,
          document: _profilesDocument,
          profile: updated,
        );
      }
    } else if (clearSecret) {
      final oldRef = existing?.secretRef ?? updated.secretRef;
      final parsed = AsrSecretRefs.parseScoped(oldRef);
      if (parsed != null) {
        store = await _bundleStoreForRef(
          oldRef,
          profileId: parsed.profileId,
          forWrite: true,
        );
      }
      // Detach the profile from the cleared secret; legacy refs are
      // read-only and are only detached from this row.
      updated = updated.copyWith(secretRef: null);
    } else if (existing != null) {
      // Validate existing credentials against the (possibly new) schema.
      final current = await _readBundleForProfile(existing);
      if (current.error != null) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.secretUnconfirmed,
          message: current.error!,
          document: _profilesDocument,
          profile: updated,
        );
      }
      if (!adapter.secretSchema.isComplete(updated, current.bundle)) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.missingCredentials,
          message: l.settingsAsrProfileCredentialMissing,
          document: _profilesDocument,
          profile: updated,
        );
      }
      // Keep the existing scoped/legacy ref when no secret operation occurs.
      updated = updated.copyWith(
        secretRef: _mergeSecretRef(existing.secretRef, updated.secretRef),
      );
    } else {
      // New profile without any credentials: only valid when schema requires
      // none (e.g. local inference).
      if (!adapter.secretSchema.isComplete(updated, AsrSecretBundle.empty)) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.missingCredentials,
          message: l.settingsAsrProfileCredentialMissing,
          document: _profilesDocument,
          profile: updated,
        );
      }
      updated = updated.copyWith(secretRef: null);
    }
    if (existing != null &&
        (writeBundle ||
            clearSecret ||
            existing.provider != updated.provider ||
            existing.baseUrl != updated.baseUrl ||
            existing.model != updated.model ||
            existing.language != updated.language ||
            existing.secretRef != updated.secretRef)) {
      // A changed configuration/credential is no longer verified.
      updated = updated.copyWith(verifiedAt: null);
    }
    final wasRuntimeActive = _runtimeActiveProfile?.id == updated.id;
    final tx = await _effectiveProfileTransaction.saveProfile(
      document: _profilesDocument,
      updated: updated,
      bundle: writeBundle ? bundle : null,
      clearSecret: clearSecret && !writeBundle,
      secretStore: store,
    );
    switch (tx) {
      case AsrProfileTxResult.committed:
      case AsrProfileTxResult.journalClearFailed:
        final next = _profilesDocument.copyWith(
          profiles: <AsrProfile>[
            for (final p in _profilesDocument.profiles)
              if (p.id == updated.id) updated else p,
            if (existing == null) updated,
          ],
        );
        _profilesDocument = next;
        _profileCorrupt = false;
        _profileBlocked = tx == AsrProfileTxResult.journalClearFailed;
        if (tx == AsrProfileTxResult.journalClearFailed) {
          _secretSavePending = true;
        } else {
          _secretSavePending = false;
        }
        _invalidateProfileCredentials();
        await _syncLegacySettingsFromProfiles(publishHealth: false);
        if (_started && wasRuntimeActive) {
          await _restartForNewSettings();
        } else if (!_started) {
          _applyConfiguredHealth();
        }
        if (tx == AsrProfileTxResult.journalClearFailed) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.journalClearFailed,
            message: l.settingsAsrProfileJournalFailed,
            document: next,
            profile: updated,
          );
        }
        return AsrProfileSaveResult.ok(
          message: writeBundle || clearSecret
              ? l.asrServiceSaved
              : l.settingsAsrProfileSaved,
          document: next,
          profile: updated,
        );
      case AsrProfileTxResult.markFailed:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.markFailed,
          message: l.settingsAsrProfileJournalFailed,
          document: _profilesDocument,
          profile: updated,
        );
      case AsrProfileTxResult.configFailed:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: l.asrErrorSaveFailed(l.settingsAsrProfileSaved),
          document: _profilesDocument,
          profile: updated,
        );
      case AsrProfileTxResult.secretUnconfirmed:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.secretUnconfirmed,
          message: l.settingsAsrProfileSecretUnconfirmed,
          document: _profilesDocument,
          profile: updated,
        );
      case AsrProfileTxResult.blocked:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.blocked,
          message: l.settingsAsrProfileBlocked,
          document: _profilesDocument,
          profile: updated,
        );
    }
  }

  String? _mergeSecretRef(String? existing, String? candidate) {
    if (AsrSecretRefs.parseScoped(candidate) != null) return candidate;
    if (AsrSecretRefs.parseScoped(existing) != null) return existing;
    return candidate ?? existing;
  }

  String _scopedRefForBackend(String profileId, AsrSecretBackend backend) =>
      switch (backend) {
        AsrSecretBackend.keychain => AsrSecretRefs.keychain(profileId),
        AsrSecretBackend.file => AsrSecretRefs.file(profileId),
        AsrSecretBackend.memory => AsrSecretRefs.memory(profileId),
      };

  Future<AsrProfileSaveResult> markProfileVerified(String profileId) async {
    if (!profilesEnabled) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: AppL10n.current.settingsAsrErrorUnknown,
        document: _profilesDocument,
      );
    }
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    final existing = _profilesDocument.profileById(profileId);
    if (existing == null) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidProfile,
        message: AppL10n.current.settingsAsrProfileNotFound,
        document: _profilesDocument,
      );
    }
    final updated = existing.copyWith(
      verifiedAt: DateTime.now().toUtc().toIso8601String(),
    );
    final ok = await _effectiveProfileStore.save(
      _profilesDocument.copyWith(
        profiles: <AsrProfile>[
          for (final p in _profilesDocument.profiles)
            if (p.id == profileId) updated else p,
        ],
      ),
    );
    if (!ok) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: AppL10n.current.settingsAsrProfileSecretSaveFailed,
        document: _profilesDocument,
        profile: existing,
      );
    }
    _profilesDocument = _profilesDocument.copyWith(
      profiles: <AsrProfile>[
        for (final p in _profilesDocument.profiles)
          if (p.id == profileId) updated else p,
      ],
    );
    return AsrProfileSaveResult.ok(
      message: AppL10n.current.settingsAsrProfileSaved,
      document: _profilesDocument,
      profile: updated,
    );
  }

  /// Deletes one profile (and activeProfileId when it pointed there) through
  /// the journaled transaction. Legacy refs are never deleted.
  Future<AsrProfileSaveResult> deleteProfile(String profileId) async {
    if (!profilesEnabled) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: AppL10n.current.settingsAsrErrorUnknown,
        document: _profilesDocument,
      );
    }
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    final l = AppL10n.current;
    if (_profileUnsupportedSchema) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.unsupportedSchema,
        message: l.settingsAsrProfileUnsupportedSchema,
        document: _profilesDocument,
      );
    }
    if (!AsrSecretRefs.isValidProfileId(profileId)) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidProfile,
        message: l.settingsAsrProfileInvalidId,
        document: _profilesDocument,
      );
    }
    final existing = _profilesDocument.profileById(profileId);
    if (existing == null) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidProfile,
        message: l.settingsAsrProfileNotFound,
        document: _profilesDocument,
      );
    }
    final wasRuntimeActive = _runtimeActiveProfile?.id == profileId;
    final previousActive = _profilesDocument.activeProfileId;
    final stores = <AsrSecretBundleStore>[];
    final scoped = AsrSecretRefs.parseScoped(existing.secretRef);
    if (scoped != null) {
      final store = await _bundleStoreForRef(
        existing.secretRef,
        profileId: scoped.profileId,
        forWrite: true,
      );
      if (store != null) stores.add(store);
    }
    final tx = await _effectiveProfileTransaction.deleteProfile(
      document: _profilesDocument,
      profileId: profileId,
      secretStores: stores,
    );
    switch (tx) {
      case AsrProfileTxResult.committed:
      case AsrProfileTxResult.journalClearFailed:
        final next = _profilesDocument.copyWith(
          profiles: <AsrProfile>[
            for (final p in _profilesDocument.profiles)
              if (p.id != profileId) p,
          ],
          clearActiveProfileId: _profilesDocument.activeProfileId == profileId,
        );
        _profilesDocument = next;
        if (profileId == AsrProfileStoreLimits.legacyProfileId) {
          _profileMigrationFallback = false;
        }
        _profileBlocked = tx == AsrProfileTxResult.journalClearFailed;
        _secretSavePending = _profileBlocked;
        if (previousActive == profileId && _lastProfileId == profileId) {
          _lastProfileId = next.profiles.isEmpty
              ? null
              : next.profiles.first.id;
        }
        _invalidateProfileCredentials();
        _resetTransportState();
        if (_started && wasRuntimeActive) {
          await stop();
        }
        await _syncLegacySettingsFromProfiles(publishHealth: false);
        _applyConfiguredHealth();
        if (tx == AsrProfileTxResult.journalClearFailed) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.journalClearFailed,
            message: l.settingsAsrProfileJournalFailed,
            document: next,
          );
        }
        return AsrProfileSaveResult.ok(
          message: l.settingsAsrProfileSaved,
          document: next,
        );
      case AsrProfileTxResult.markFailed:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.markFailed,
          message: l.settingsAsrProfileJournalFailed,
          document: _profilesDocument,
        );
      case AsrProfileTxResult.configFailed:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: l.asrErrorSaveFailed(l.settingsAsrProfileNotFound),
          document: _profilesDocument,
        );
      case AsrProfileTxResult.secretUnconfirmed:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.secretUnconfirmed,
          message: l.settingsAsrProfileSecretUnconfirmed,
          document: _profilesDocument,
        );
      case AsrProfileTxResult.blocked:
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.blocked,
          message: l.settingsAsrProfileBlocked,
          document: _profilesDocument,
        );
    }
  }

  // ── Runtime integration helpers (called by AsrService internals) ─────

  Future<AsrSettings> _loadSettingsWithProfiles({
    required bool publishHealth,
  }) async {
    await loadProfiles(publishHealth: false);
    if (publishHealth && !_started && !_shuttingDown) {
      if (_profilesLoaded &&
          (_profileUnsupportedSchema || _profileCorrupt || _profileBlocked)) {
        final l = AppL10n.current;
        _setHealth(AsrServiceHealth.unavailable);
        _setDetail(
          _profileUnsupportedSchema
              ? l.settingsAsrProfileUnsupportedSchema
              : _profileCorrupt
              ? l.settingsAsrProfileCorrupt
              : l.settingsAsrProfileBlocked,
        );
      } else {
        _applyConfiguredHealth();
      }
    }
    return _settings;
  }

  /// Returns null when the legacy transport path should continue, otherwise a
  /// terminal preparation outcome for the active profile.
  Future<_Preparation?> _prepareProfileRuntime(int epoch) async {
    if (!profilesEnabled) return null;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    final l = AppL10n.current;
    if (_profileUnsupportedSchema) {
      return _Preparation.fail(
        l.settingsAsrProfileUnsupportedSchema,
        configError: true,
      );
    }
    if (_profileCorrupt) {
      return _Preparation.fail(l.settingsAsrProfileCorrupt, configError: true);
    }
    if (_profileBlocked) {
      return _Preparation.fail(l.settingsAsrProfileBlocked, configError: true);
    }
    final profile = _runtimeActiveProfile;
    if (profile == null) {
      return _Preparation.fail(
        l.settingsAsrErrorNotConfigured,
        configError: true,
      );
    }
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter == null) {
      return _Preparation.fail(
        l.settingsAsrErrorNotConfigured,
        configError: true,
      );
    }
    final secret = await _readBundleForProfile(profile, useCache: true);
    if (secret.error != null) {
      return _Preparation.fail(secret.error!, configError: true);
    }
    final enforceCredentials =
        !(_isLegacyMigrationProfile(profile) &&
            profile.provider == AsrProviderIds.openAi);
    if (enforceCredentials &&
        !adapter.secretSchema.isComplete(profile, secret.bundle)) {
      return _Preparation.fail(
        l.settingsAsrProfileCredentialMissing,
        configError: true,
      );
    }
    if (adapter.plan(profile) == AsrPreparationPlan.none) {
      if (_credentialsBlocked(epoch) != null) {
        return _credentialsBlocked(epoch)!;
      }
      _transport = _profileTransportFor(profile, adapter);
      _transportPrepared = true;
      _transportNote = null;
      return const _Preparation.ok();
    }
    // Health/models plans continue through the legacy HTTP probe. Cache the
    // bundle so _ensureKey uses the profile's scoped credentials.
    _profileSecretCache = secret.bundle;
    _profileSecretCacheKey = '${profile.id}|${profile.secretRef ?? ''}';
    _profileSecretCacheError = null;
    return null;
  }

  _Transport _profileTransportFor(
    AsrProfile profile,
    AsrProviderAdapter adapter,
  ) {
    if (adapter.capabilities.supportsStream &&
        (profile.mode != AsrMode.batch ||
            !adapter.capabilities.supportsBatch)) {
      return _Transport.stream;
    }
    if (adapter.capabilities.supportsBatch) return _Transport.batch;
    if (adapter.capabilities.supportsStream) return _Transport.stream;
    return _Transport.none;
  }

  Future<String?> _ensureProfileKey() async {
    final profile = _runtimeActiveProfile;
    if (profile == null) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = AppL10n.current.settingsAsrErrorNotConfigured;
      return _apiKeyError;
    }
    if (_profileBlocked) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = AppL10n.current.settingsAsrProfileBlocked;
      return _apiKeyError;
    }
    final secret = await _readBundleForProfile(profile, useCache: true);
    if (secret.error != null) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = secret.error;
      return _apiKeyError;
    }
    final apiKey = secret.bundle.apiKey;
    if (apiKey.isEmpty) {
      final adapter = AsrProviderRegistry.byId(profile.provider);
      final required =
          adapter?.secretSchema.requiredFields(profile) ?? const <String>{};
      final allowAnonymousCompat =
          _isLegacyMigrationProfile(profile) &&
          profile.provider == AsrProviderIds.openAi;
      if (required.contains(AsrSecretFields.apiKey) && !allowAnonymousCompat) {
        _apiKey = null;
        _apiKeyLoaded = true;
        _apiKeyError = AppL10n.current.settingsAsrProfileCredentialMissing;
        return _apiKeyError;
      }
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = null;
      return null;
    }
    if (!isAsrKeyHeaderSafe(apiKey)) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = AppL10n.current.asrSecretInvalidStoredKey;
      _log('[ASR] stored API Key rejected: invalid header characters');
      return _apiKeyError;
    }
    _apiKey = apiKey;
    _apiKeyLoaded = true;
    _apiKeyError = null;
    return null;
  }

  /// Syncs the legacy migrated profile after a legacy `applySettings` save so
  /// the Hub list and the old editor never diverge.
  Future<void> _syncCompatProfileFromLegacy(AsrSettings settings) async {
    if (!profilesEnabled || !_profilesLoaded) return;
    if (_profileUnsupportedSchema || _profileCorrupt) return;
    AsrProfile? profile = _runtimeActiveProfile;
    if (profile == null) {
      // First-ever legacy save when no schema-2 document exists yet: create
      // the migrated profile shape so the Hub list and probe path agree with
      // a one-time migration. Existing non-empty profile documents with no
      // active profile (user chose Off) are left untouched.
      if (_profilesDocument.profiles.isNotEmpty) return;
      final legacyId = AsrProfileStoreLimits.legacyProfileId;
      profile = AsrProfile(
        id: legacyId,
        label: settings.protocol == AsrApiProtocol.inference
            ? AsrProviderIds.inference
            : 'OpenAI',
        provider: settings.protocol == AsrApiProtocol.inference
            ? AsrProviderIds.inference
            : AsrProviderIds.openAi,
        baseUrl: settings.baseUrl,
        model: settings.model,
        language: settings.language,
        mode: settings.protocol == AsrApiProtocol.inference
            ? AsrMode.batch
            : settings.mode,
        chunkSeconds: settings.chunkSeconds,
        timeoutMs: settings.timeoutMs,
        secretRef: switch (settings.apiKeyRef) {
          AsrSettings.apiKeyRefKeychain => AsrSecretRefs.legacyKeychain,
          AsrSettings.apiKeyRefFile => AsrSecretRefs.legacyFile,
          _ => null,
        },
      );
      final nextDoc = _profilesDocument.copyWith(
        profiles: <AsrProfile>[..._profilesDocument.profiles, profile],
      );
      final saved = await _effectiveProfileStore.save(nextDoc);
      if (saved) {
        _profilesDocument = nextDoc;
        _profileMigrationFallback = true;
        _lastProfileId ??= legacyId;
      }
      return;
    }
    if (profile.provider != AsrProviderIds.openAi &&
        profile.provider != AsrProviderIds.inference) {
      return;
    }
    final nextProfile = AsrProfile(
      id: profile.id,
      label: profile.label,
      provider: profile.provider,
      baseUrl: settings.baseUrl,
      model: settings.model,
      language: settings.language,
      mode: settings.protocol == AsrApiProtocol.inference
          ? AsrMode.batch
          : settings.mode,
      chunkSeconds: settings.chunkSeconds,
      timeoutMs: settings.timeoutMs,
      options: profile.options,
      secretRef: profile.secretRef,
      verifiedAt: profile.verifiedAt,
    );
    final nextDoc = _profilesDocument.copyWith(
      profiles: <AsrProfile>[
        for (final p in _profilesDocument.profiles)
          if (p.id == nextProfile.id) nextProfile else p,
      ],
    );
    final saved = await _effectiveProfileStore.save(nextDoc);
    if (saved) _profilesDocument = nextDoc;
  }

  /// Profile-mode counterpart of legacy setEnabled: toggles activeProfileId
  /// (remembering the last active id for re-enable) without network traffic.
  Future<bool> _applyProfileEnabled(bool enabled) async {
    if (!profilesEnabled) return false;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (_profileUnsupportedSchema || _profileCorrupt || _profileBlocked) {
      _lastEnabledSaveFailed = true;
      return true;
    }
    String? target;
    if (enabled) {
      target =
          _profilesDocument.activeProfileId ??
          _lastProfileId ??
          (_profilesDocument.profiles.isEmpty
              ? null
              : _profilesDocument.profiles.first.id);
      if (target == null) {
        // No profile to activate: same no-op as legacy unconfigured setting.
        _lastEnabledSaveFailed = false;
        return true;
      }
      if (_profilesDocument.profileById(target) == null) {
        target = _profilesDocument.profiles.isEmpty
            ? null
            : _profilesDocument.profiles.first.id;
      }
      if (target == null) {
        _lastEnabledSaveFailed = false;
        return true;
      }
    }
    final next = _profilesDocument.copyWith(
      activeProfileId: target,
      clearActiveProfileId: target == null,
    );
    if (next.activeProfileId == _profilesDocument.activeProfileId) {
      _lastEnabledSaveFailed = false;
      final same = _runtimeActiveProfile;
      if (same != null) {
        _settings = _settingsFromProfile(same, enabled: target != null);
        _settingsLoaded = true;
        _endpoint = AsrEndpoint.tryParse(_settings.baseUrl);
      }
      return true;
    }
    try {
      final saved = await _effectiveProfileStore.save(next);
      if (!saved) {
        _lastEnabledSaveFailed = true;
        return true;
      }
    } catch (error) {
      _lastEnabledSaveFailed = true;
      _log(
        '[ASR] profile enabled save failed: '
        '${redactAsrSecretText('$error', secret: _apiKey)}',
      );
      return true;
    }
    _profilesDocument = next;
    if (target != null) _lastProfileId = target;
    _lastEnabledSaveFailed = false;
    final profile = _runtimeActiveProfile;
    if (profile != null) {
      _settings = _settingsFromProfile(profile, enabled: target != null);
      _settingsLoaded = true;
      _endpoint = AsrEndpoint.tryParse(_settings.baseUrl);
    } else {
      _settings = const AsrSettings();
      _settingsLoaded = true;
      _endpoint = null;
    }
    _invalidateProfileCredentials();
    _resetTransportState();
    return true;
  }
}
