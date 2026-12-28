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
      _secretSavePending = false;
      _saveJournalRecord = null;
      return document;
    }
    _saveJournalRecord = record;
    if (record.isV2 && record.profileId != null) {
      final recovered = await _effectiveProfileTransaction.recoverPending(
        secretStoreResolver: (profileId, targetRef) => _bundleStoreForRefNow(
          targetRef,
          profileId: profileId,
          forWrite: true,
        ),
      );
      if (recovered == AsrProfileTxResult.committed) {
        _profileBlocked = false;
        _secretSavePending = false;
        _saveJournalRecord = null;
        try {
          return await _effectiveProfileStore.load();
        } catch (_) {
          return document;
        }
      }
      _profileBlocked = true;
      _secretSavePending = true;
      return document;
    }
    // Legacy v1 marker or unreadable journal: keep every profile path blocked
    // until the legacy save with a key operation (or explicit resolution)
    // finishes.
    _profileBlocked = true;
    _secretSavePending = true;
    return document;
  }

  /// Applies the active profile to the legacy [AsrSettings] snapshot so the
  /// existing service paths (health, switch, legacy editor) stay consistent.
  Future<void> _syncLegacySettingsFromProfiles({
    required bool publishHealth,
    bool preserveLocalRuntime = false,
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
      enabled:
          _profilesDocument.activeProfileId == profile.id &&
          _profilesDocument.autoTranscribe,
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
    if (!preserveLocalRuntime) {
      _endpoint = AsrLocalEngineProfile.matches(profile)
          ? _runtimeLocalEngineEndpointFor(profile)
          : AsrEndpoint.tryParse(derived.baseUrl);
      if (changed) {
        _invalidateProfileCredentials();
        _resetTransportState();
      }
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
    if (record != null) {
      _profileBlocked = true;
      _secretSavePending = true;
    } else {
      _secretSavePending = false;
      _profileBlocked = false;
    }
  }

  AsrSettings _settingsFromProfile(
    AsrProfile profile, {
    required bool enabled,
  }) {
    final isInference = profile.provider == AsrProviderIds.inference;
    final isLocalEngine = AsrLocalEngineProfile.matches(profile);
    // The local engine profile has no persisted base URL: its endpoint is
    // resolved on demand into an in-memory runtime copy. Never fall back to
    // the plain inference default (which would point at :8080).
    final baseUrl = isLocalEngine
        ? ''
        : profile.baseUrl.trim().isNotEmpty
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
    _localRuntimeProfile = null;
  }

  void _resetTransportState() {
    _transportPrepared = false;
    _transport = _Transport.none;
    _autoDowngradeToBatch = false;
    _transportNote = null;
    _localRuntimeProfile = null;
  }

  /// Resolves the store for one profile's scoped or legacy secret reference.
  Future<AsrSecretBundleStore?> _bundleStoreForRef(
    String? ref, {
    required String profileId,
    required bool forWrite,
  }) async =>
      _bundleStoreForRefNow(ref, profileId: profileId, forWrite: forWrite);

  AsrSecretBundleStore? _bundleStoreForRefNow(
    String? ref, {
    required String profileId,
    required bool forWrite,
  }) {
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
        String? raw;
        if (_secretStoreOverride != null) {
          raw = await _secretStoreOverride.read();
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
            raw = await store.read();
            if ((raw == null || raw.isEmpty) &&
                !AsrSecretRefs.isLegacy(profile.secretRef)) {
              error = l.asrSecretUnavailable(store.backend.label);
            }
          }
        }
        if (raw != null && raw.isNotEmpty) {
          final candidate = AsrSecretBundle(apiKey: raw.trim());
          if (!candidate.isValid) {
            error = l.asrSecretInvalidStoredKey;
            _log('[ASR] stored API Key rejected: invalid header characters');
          } else {
            bundle = candidate;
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
      _log('[ASR] profile secret read failed: ${_redactSensitive('$err')}');
    }
    if (bundle != null) _rememberSecrets(bundle.values);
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
    if (_profileBlocked || _secretSavePending) {
      return AsrProfileCredentialStatus.unconfirmed;
    }
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter == null) return AsrProfileCredentialStatus.missing;
    final required = adapter.secretSchema.requiredFields(profile);
    if (required.isEmpty) return AsrProfileCredentialStatus.complete;
    final ref = profile.secretRef;
    if (ref == null || ref.isEmpty) {
      return AsrProfileCredentialStatus.missing;
    }
    try {
      if (AsrSecretRefs.isLegacy(ref) || ref == AsrSecretRefs.legacyKeychain) {
        // Legacy default-account Keychain lookup retains the pre-profile
        // migration query (and never reads the secret just for a UI badge).
        if (ref == AsrSecretRefs.legacyKeychain) {
          final store = KeychainAsrSecretStore(
            channel: _keychainChannel,
            probeTimeout: _keychainProbeTimeout,
          );
          final exists = await store.exists();
          if (!exists) return AsrProfileCredentialStatus.missing;
          if (required.length <= 1) {
            return AsrProfileCredentialStatus.complete;
          }
          final result = await _readBundleForProfile(profile);
          if (result.error != null) {
            return AsrProfileCredentialStatus.unconfirmed;
          }
          return adapter.secretSchema.isComplete(profile, result.bundle)
              ? AsrProfileCredentialStatus.complete
              : AsrProfileCredentialStatus.missing;
        }
        final store = _fileStore ?? FileAsrSecretStore();
        final exists = await store.exists();
        if (!exists) return AsrProfileCredentialStatus.missing;
        if (required.length <= 1) {
          return AsrProfileCredentialStatus.complete;
        }
        final result = await _readBundleForProfile(profile);
        if (result.error != null) {
          return AsrProfileCredentialStatus.unconfirmed;
        }
        return adapter.secretSchema.isComplete(profile, result.bundle)
            ? AsrProfileCredentialStatus.complete
            : AsrProfileCredentialStatus.missing;
      }
      final parsed = AsrSecretRefs.parseScoped(ref);
      if (parsed == null) return AsrProfileCredentialStatus.missing;
      final store = await _bundleStoreForRef(
        ref,
        profileId: parsed.profileId,
        forWrite: false,
      );
      if (store == null) return AsrProfileCredentialStatus.missing;
      final exists = await store.exists();
      if (!exists) return AsrProfileCredentialStatus.missing;
      if (required.length <= 1) {
        // A single-field bundle that exists is complete; the badge never
        // reads the full secret JSON in the common single-key case.
        return AsrProfileCredentialStatus.complete;
      }
      final result = await _readBundleForProfile(profile);
      if (result.error != null) return AsrProfileCredentialStatus.unconfirmed;
      return adapter.secretSchema.isComplete(profile, result.bundle)
          ? AsrProfileCredentialStatus.complete
          : AsrProfileCredentialStatus.missing;
    } catch (_) {
      return AsrProfileCredentialStatus.unconfirmed;
    }
  }

  Future<bool> profileHasRequiredCredentials(AsrProfile profile) async =>
      await profileCredentialStatus(profile) ==
      AsrProfileCredentialStatus.complete;

  Future<AsrTranscriptionTestResult> testProfile(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool persistVerification = false,
  }) async {
    final outcome = await testProfileForVerification(
      profile,
      secretFields: secretFields,
      persistVerification: persistVerification,
    );
    return outcome.result;
  }

  /// Runs the synthetic-tone profile test and also reports the fingerprint of
  /// the credential bundle that was actually tested, or null when the test
  /// stopped before credentials were resolved.
  Future<
    ({AsrTranscriptionTestResult result, String? testedCredentialFingerprint})
  >
  testProfileForVerification(
    AsrProfile profile, {
    AsrSecretBundle? secretFields,
    bool persistVerification = false,
  }) async {
    final l = AppL10n.current;
    if (_testing) {
      return (
        result: AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.busy,
          message: l.asrTestBusy,
        ),
        testedCredentialFingerprint: null,
      );
    }
    _testing = true;
    final epoch = _credentialsEpoch;
    AsrSecretBundle? resolvedBundle;
    String? fingerprint;
    try {
      if (_profileBlocked) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyUnavailable,
            message: l.settingsAsrProfileBlocked,
          ),
          testedCredentialFingerprint: null,
        );
      }
      if (_secretSavePending) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyUnavailable,
            message: l.asrSecretKeyStateUnconfirmed,
          ),
          testedCredentialFingerprint: null,
        );
      }
      final adapter = AsrProviderRegistry.byId(profile.provider);
      if (adapter == null) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.invalidUrl,
            message: l.settingsAsrErrorNotConfigured,
          ),
          testedCredentialFingerprint: null,
        );
      }
      if (adapter.capabilities.requiresBaseUrl &&
          profile.baseUrl.trim().isEmpty) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.invalidUrl,
            message: l.settingsAsrProfileBaseUrlRequired,
          ),
          testedCredentialFingerprint: null,
        );
      }
      var effectiveProfile = profile;
      if (AsrLocalEngineProfile.matches(profile)) {
        final resolution = await _resolveLocalEngineProfile(profile);
        if (_credentialsBlocked(epoch) != null ||
            _profileBlocked ||
            _secretSavePending) {
          return (
            result: AsrTranscriptionTestResult(
              kind: AsrTranscriptionTestKind.stale,
              message: l.asrSecretKeyStateUnconfirmed,
            ),
            testedCredentialFingerprint: null,
          );
        }
        if (!resolution.ok) {
          final key = resolution.failureKey!;
          final rendered = _renderAsrErrorKey(key);
          return (
            result: AsrTranscriptionTestResult(
              kind: AsrTranscriptionTestKind.network,
              message: rendered.isEmpty ? l.settingsAsrErrorUnknown : rendered,
            ),
            testedCredentialFingerprint: null,
          );
        }
        effectiveProfile = resolution.profile!;
      }
      var resolved = await _readBundleForProfile(profile);
      if (_credentialsBlocked(epoch) != null ||
          _profileBlocked ||
          _secretSavePending) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.stale,
            message: l.asrSecretKeyStateUnconfirmed,
          ),
          testedCredentialFingerprint: null,
        );
      }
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
      resolvedBundle = resolved.bundle.filteredTo(
        adapter.secretSchema.allowedFields(profile),
      );
      if (!resolvedBundle.isValid) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyUnavailable,
            message: l.settingsAsrProfileInvalidSecret,
          ),
          testedCredentialFingerprint: null,
        );
      }
      _rememberSecrets(resolvedBundle.values);
      if (!adapter.secretSchema.isComplete(profile, resolvedBundle)) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.keyUnavailable,
            message: l.settingsAsrProfileCredentialMissing,
          ),
          testedCredentialFingerprint: null,
        );
      }
      fingerprint = asrCredentialFingerprint(resolvedBundle);
      final timeoutMs = effectiveProfile.timeoutMs.clamp(
        AsrSettings.minTimeoutMs,
        AsrSettings.maxTimeoutMs,
      );
      final wav = buildWav16k(buildAsrTestPcm16k());
      String text;
      if (profile.provider == AsrProviderIds.xfyunLfasr) {
        final lfasr =
            AsrProviderRegistry.requireAdapter(profile.provider) as dynamic;
        final lfasrProfile = profile.copyWith(
          options: <String, Object?>{
            ...profile.options,
            'fileMode': AsrXfyunLfasrAdapter.fileModeLfasr,
          },
        );
        final result = await lfasr.transcribeFile(
          lfasrProfile,
          resolvedBundle,
          wav,
          client: _httpClient,
          pollInterval: const Duration(seconds: 1),
          maxPollCount: 120,
          retryPolicy: _retryPolicy,
        );
        text = result.text as String;
      } else {
        // Prefer batch for auto/batch modes when the adapter supports it:
        // remote OpenAI-compatible providers never implement `/v1/stream`,
        // and legacy migrated auto profiles must keep using the batch POST.
        final preferBatch =
            adapter.capabilities.supportsBatch &&
            effectiveProfile.mode != AsrMode.stream;
        if (!preferBatch && adapter.capabilities.supportsStream) {
          final pcm16 = buildAsrTestPcm16k();
          final streamPcm = effectiveProfile.provider == AsrProviderIds.openAi
              ? _upsampleTestPcm16To48k(pcm16)
              : Uint8List.fromList(pcm16);
          text = await _runStreamTest(
            effectiveProfile,
            adapter,
            resolvedBundle,
            streamPcm,
            Duration(milliseconds: timeoutMs),
          );
        } else if (adapter.capabilities.supportsBatch) {
          if (AsrLocalEngineProfile.matches(effectiveProfile)) {
            await HotwordStore.ensureLoaded();
            if (_credentialsBlocked(epoch) != null ||
                _profileBlocked ||
                _secretSavePending) {
              return (
                result: AsrTranscriptionTestResult(
                  kind: AsrTranscriptionTestKind.stale,
                  message: l.asrSecretKeyStateUnconfirmed,
                ),
                testedCredentialFingerprint: fingerprint,
              );
            }
          }
          final request = adapter.buildBatch(
            effectiveProfile,
            resolvedBundle,
            wav16k: wav,
          );
          Future<AsrHttpResult> sendRequest() => _httpClient.send(
            request,
            timeout: Duration(milliseconds: timeoutMs),
          );
          final result = AsrLocalEngineProfile.matches(profile)
              ? await _localEngineService.trackRequest(sendRequest)
              : await sendRequest();
          text = _parseAsrReply(adapter, result).text;
        } else {
          return (
            result: AsrTranscriptionTestResult(
              kind: AsrTranscriptionTestKind.invalidUrl,
              message: l.settingsAsrErrorNotConfigured,
            ),
            testedCredentialFingerprint: fingerprint,
          );
        }
      }
      if (_credentialsBlocked(epoch) != null ||
          _profileBlocked ||
          _secretSavePending) {
        return (
          result: AsrTranscriptionTestResult(
            kind: AsrTranscriptionTestKind.stale,
            message: l.asrSecretKeyStateUnconfirmed,
          ),
          testedCredentialFingerprint: fingerprint,
        );
      }
      final mapped = AsrService._mapTranscriptionTestText(text);
      // Every return before the fingerprint assignment is a non-success kind,
      // so a success result always carries a computed fingerprint here.
      if (mapped.isSuccess && persistVerification) {
        await markProfileVerifiedFromTest(
          profile,
          testedCredentialFingerprint: fingerprint,
        );
      }
      return (result: mapped, testedCredentialFingerprint: fingerprint);
    } on AsrProviderException catch (error) {
      return (
        result: _mapProviderTestError(error.error),
        testedCredentialFingerprint: fingerprint,
      );
    } on AsrTransportException catch (error) {
      return (
        result: AsrService._mapTranscriptionTestError(
          error,
          timeoutMs: profile.timeoutMs,
        ),
        testedCredentialFingerprint: fingerprint,
      );
    } catch (error) {
      final safe = _redactSensitive(
        '$error',
        extra: resolvedBundle?.values ?? const <String>[],
      );
      _log('[ASR] profile test failed: $safe');
      return (
        result: AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.network,
          message: l.settingsAsrProfileTestFailed(_safeTestError(safe)),
        ),
        testedCredentialFingerprint: fingerprint,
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
    Uint8List pcm,
    Duration timeout,
  ) async {
    final completer = Completer<String>();
    final ready = Completer<void>();
    var settled = false;
    var timedOut = false;
    void succeed(String text) {
      if (settled || completer.isCompleted) return;
      settled = true;
      completer.complete(text);
    }

    void fail(AsrProviderError error) {
      if (settled || completer.isCompleted) return;
      settled = true;
      completer.completeError(AsrProviderException(error));
    }

    AsrStreamSession? session;
    StreamSubscription<AsrStreamEvent>? sub;
    try {
      session = adapter.openStream(
        profile,
        bundle,
        AsrStreamOutput(
          onReady: () {
            if (!ready.isCompleted) ready.complete();
          },
          onFinal: succeed,
          onError: fail,
        ),
      );
      // Listen immediately so no event emitted by close() can become an
      // unhandled asynchronous error while we await send/close below.
      sub = session.events.listen(
        (event) {
          if (event.type == AsrStreamEventType.ready) {
            if (!ready.isCompleted) ready.complete();
          } else if (event.type == AsrStreamEventType.finalText) {
            succeed(event.text ?? '');
          } else if (event.type == AsrStreamEventType.error &&
              event.error != null) {
            fail(event.error!);
          }
        },
        onError: (Object error) {
          fail(
            AsrProviderError(
              kind: AsrProviderErrorKind.network,
              userMessageKey: AsrErrorKeys.network,
              retryable: true,
            ),
          );
        },
      );
      unawaited(completer.future.then((_) {}, onError: (_) {}));
      // Wait for the handshake (onReady or an early final/error) before
      // sending audio: streaming adapters drop or mis-order pre-ready audio.
      await Future.any<void>(<Future<void>>[
        ready.future,
        completer.future.then<void>((_) {}, onError: (_) {}),
      ]).timeout(timeout);
      if (!settled && !completer.isCompleted) {
        const chunk = 3200;
        for (var i = 0; i < pcm.length; i += chunk) {
          final end = (i + chunk < pcm.length) ? i + chunk : pcm.length;
          session.sendPcm16(Uint8List.sublistView(pcm, i, end));
        }
        final closing = session.close();
        await Future.any<void>(<Future<void>>[
          closing,
          completer.future.then<void>((_) {}, onError: (_) {}),
        ]).timeout(timeout);
      }
      return await completer.future.timeout(timeout);
    } on TimeoutException {
      timedOut = true;
      fail(
        const AsrProviderError(
          kind: AsrProviderErrorKind.timeout,
          userMessageKey: AsrErrorKeys.timeout,
          retryable: true,
        ),
      );
      return await completer.future;
    } finally {
      await sub?.cancel();
      final active = session;
      if (active != null) {
        try {
          if (timedOut && active is AsrCancellableStreamSession) {
            await active.cancel().timeout(const Duration(seconds: 1));
          } else {
            await active.close().timeout(const Duration(seconds: 1));
          }
        } catch (_) {
          // Best effort: the session may already be closed or failed.
        }
      }
    }
  }

  AsrTranscriptionTestResult _mapProviderTestError(AsrProviderError error) {
    final l = AppL10n.current;
    final status = error.httpStatus;
    if (status != null && status >= 400 && status <= 599) {
      if (error.kind == AsrProviderErrorKind.auth) {
        return AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.authFailed,
          statusCode: status,
          message: l.asrTestAuthFailed('$status'),
        );
      }
      return AsrTranscriptionTestResult(
        kind: AsrTranscriptionTestKind.httpFailure,
        statusCode: status,
        message: switch (status) {
          400 => l.asrTestHttp400,
          404 => l.asrTestHttp404,
          413 => l.asrTestHttp413,
          415 => l.asrTestHttp415,
          422 => l.asrTestHttp422,
          429 => l.asrTestHttp429,
          _ =>
            status >= 500
                ? l.asrTestHttpServerError(status)
                : l.asrTestHttpRejected('$status'),
        },
      );
    }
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
      AsrErrorKeys.localFileNotSupported => l.settingsAsrErrorFileNotSupported,
      AsrErrorKeys.localModelMissing => l.settingsAsrErrorLocalModelMissing,
      AsrErrorKeys.localEngineUnavailable =>
        l.settingsAsrErrorLocalEngineUnavailable,
      AsrErrorKeys.localEngineStartFailed =>
        l.settingsAsrErrorLocalEngineStartFailed,
      AsrErrorKeys.localEngineNotReady =>
        l.settingsAsrErrorLocalEngineNotReady,
      AsrErrorKeys.localTranscriptionIncomplete =>
        l.settingsAsrErrorLocalTranscriptionIncomplete,
      _ => l.settingsAsrErrorUnknown,
    };
  }

  String _safeTestError(String raw) {
    final clean = raw.replaceAll(RegExp(r'[\u0000-\u001F\u007F]+'), ' ').trim();
    return clean.length > 160 ? '${clean.substring(0, 160)}…' : clean;
  }

  /// Switches the active profile (null = Off). Writes only `activeProfileId`:
  /// no network requests, no probe and no legacy settings rewrite inside this
  /// method. When the service is already running and a profile is selected it
  /// aborts old sessions and keeps the switch enabled so the next
  /// prepare/start uses the new profile instead of silently dropping to
  /// stopped.
  Future<bool> setActiveProfile(String? profileId) async {
    if (!profilesEnabled) return false;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (_profileUnsupportedSchema || _profileCorrupt) return false;
    if (profileId != null && (_profileBlocked || _secretSavePending)) {
      return false;
    }
    if (profileId != null && _profilesDocument.profileById(profileId) == null) {
      return false;
    }
    final previousActive = _runtimeActiveProfile;
    final next = _profilesDocument.copyWith(
      activeProfileId: profileId,
      clearActiveProfileId: profileId == null,
    );
    final saved = await _effectiveProfileStore.save(next);
    if (!saved) return false;
    _profilesDocument = next;
    if (previousActive != null &&
        AsrLocalEngineProfile.matches(previousActive) &&
        profileId != previousActive.id) {
      await _stopLocalEngineRuntime();
    }
    // An explicit Hub selection (including Off) settles the one-time legacy
    // fallback: the persisted activeProfileId is now authoritative.
    _profileMigrationFallback = false;
    if (profileId != null) _lastProfileId = profileId;
    _invalidateProfileCredentials();
    _resetTransportState();
    _credentialsEpoch++;
    _preparing = null;
    final wasStarted = _started;
    if (wasStarted && profileId == null) {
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
    if (profileId != null && wasStarted) {
      await _restartForNewSettings();
    } else {
      _applyConfiguredHealth();
    }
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
    profile = _stripLocalEngineRuntimeOptions(profile);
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
      _log('[ASR] saving over a corrupt profiles file (backup preserved)');
    }
    final existingInitial = _profilesDocument.profileById(profile.id);
    var existing = existingInitial;
    final incomingRaw = secretFields ?? AsrSecretBundle.empty;
    var resolvingBlocked = false;
    var recoveredClearAndContinue = false;
    if (_profileBlocked || _secretSavePending) {
      var journalExists = true;
      try {
        journalExists = await _saveJournal.exists();
      } catch (_) {
        journalExists = true;
      }
      if (!journalExists) {
        _profileBlocked = false;
        _secretSavePending = false;
        _saveJournalRecord = null;
      }
    }
    if (_profileBlocked || _secretSavePending) {
      AsrSecretSaveRecord? pending;
      try {
        pending = await _saveJournal.read();
      } catch (_) {
        pending = null;
      }
      if (pending != null) _saveJournalRecord = pending;
      if (pending != null &&
          pending.isV2 &&
          pending.profileId == profile.id &&
          pending.isClear) {
        // Roll an interrupted clear forward (or roll the marker back when the
        // config write never landed) before this save. This both prevents a
        // later save from discarding the user's edits after a no-op recovery
        // and deletes any orphaned old credential before a backend switch.
        final oldTargetRef = pending.targetRef;
        final recovered = await _effectiveProfileTransaction.recoverPending(
          secretStoreResolver: (profileId, targetRef) => _bundleStoreForRefNow(
            targetRef,
            profileId: profileId,
            forWrite: true,
          ),
        );
        if (recovered != AsrProfileTxResult.committed) {
          _profileBlocked = true;
          _secretSavePending = true;
          return _profileTxFailureResultWithProfile(
            recovered,
            existing ?? profile,
          );
        }
        await _reloadProfilesAfterResolution();
        _profileBlocked = false;
        _secretSavePending = false;
        _saveJournalRecord = null;
        _invalidateProfileCredentials();
        _resetTransportState();
        _credentialsEpoch++;
        _preparing = null;
        await _syncLegacySettingsFromProfiles(publishHealth: false);
        if (_started) {
          await _restartForNewSettings();
        } else {
          _applyConfiguredHealth();
        }
        final reloaded = _profilesDocument.profileById(profile.id);
        if (profile.secretRef != null &&
            profile.secretRef == oldTargetRef &&
            reloaded?.secretRef != profile.secretRef) {
          profile = profile.copyWith(secretRef: reloaded?.secretRef);
        }
        existing = reloaded;
        resolvingBlocked = false;
        recoveredClearAndContinue = true;
      } else if (pending != null &&
          pending.isV2 &&
          pending.profileId == profile.id &&
          !pending.isDelete) {
        final hasCredentialOp = incomingRaw.isNotEmpty || clearSecret;
        if (hasCredentialOp) {
          // A pending write is resolved by re-saving with credentials; a
          // pending clear was already rolled forward above.
          resolvingBlocked = pending.isWrite;
        } else if (pending.isWrite && existing != null) {
          final current = await _readBundleForProfile(existing);
          if (current.error == null && current.bundle.isNotEmpty) {
            resolvingBlocked = true;
          }
        }
      }
      if (!resolvingBlocked && !recoveredClearAndContinue) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.blocked,
          message: l.settingsAsrProfileBlocked,
          document: _profilesDocument,
          profile: profile,
        );
      }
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
    if (adapter.capabilities.requiresBaseUrl &&
        profile.baseUrl.trim().isEmpty) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidProfile,
        message: l.settingsAsrProfileBaseUrlRequired,
        document: _profilesDocument,
        profile: profile,
      );
    }
    if (!incomingRaw.isValid) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidCredentials,
        message: l.settingsAsrProfileInvalidSecret,
        document: _profilesDocument,
        profile: profile,
      );
    }
    // P2-17: only persist fields allowed by the selected auth mode/schema.
    final allowed = adapter.secretSchema.allowedFields(profile);
    final incoming = incomingRaw.filteredTo(allowed);
    var bundle = incoming;
    var writeBundle = bundle.isNotEmpty;
    if (!writeBundle && resolvingBlocked && existing != null) {
      final current = await _readBundleForProfile(existing);
      if (current.error != null || current.bundle.isEmpty) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.secretUnconfirmed,
          message: current.error ?? l.settingsAsrProfileSecretUnconfirmed,
          document: _profilesDocument,
          profile: existing,
        );
      }
      bundle = current.bundle.filteredTo(allowed);
      writeBundle = bundle.isNotEmpty;
    } else if (writeBundle &&
        !clearSecret &&
        keepExistingSecret &&
        existing != null) {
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
        ).filteredTo(allowed);
        writeBundle = bundle != current.bundle.filteredTo(allowed);
      }
    }
    if (clearSecret) {
      // Clearing replaces the old bundle: when new fields are supplied only
      // those fields are stored; an empty incoming bundle clears everything.
      bundle = incoming;
      writeBundle = bundle.isNotEmpty;
    }
    if (resolvingBlocked && bundle.isNotEmpty) writeBundle = true;
    if (writeBundle && !bundle.isValid) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.invalidCredentials,
        message: l.settingsAsrProfileInvalidSecret,
        document: _profilesDocument,
        profile: profile,
      );
    }
    var updated = profile;
    if (!AsrSecretRefs.isValidForProfile(updated.secretRef, updated.id)) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: l.settingsAsrProfileInvalidId,
        document: _profilesDocument,
        profile: updated,
      );
    }
    AsrSecretBundleStore? store = _profileSecretStoreOverride;
    if (writeBundle) {
      if (updated.secretRef == null ||
          AsrSecretRefs.isLegacy(updated.secretRef) ||
          AsrSecretRefs.parseScoped(updated.secretRef) == null) {
        final reusable = existing?.secretRef;
        if (reusable != null &&
            !AsrSecretRefs.isLegacy(reusable) &&
            AsrSecretRefs.parseScoped(reusable) != null &&
            AsrSecretRefs.isValidForProfile(reusable, updated.id)) {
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
            log: (message) => _log('[ASR] secret backend fallback: $message'),
          );
          updated = updated.copyWith(
            secretRef: _scopedRefForBackend(updated.id, store.backend),
          );
        }
      }
      if (store == null) {
        final ref = updated.secretRef;
        final parsed = AsrSecretRefs.parseScoped(ref);
        if (parsed == null || parsed.profileId != updated.id) {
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
        if (store != null &&
            store.backend == AsrSecretBackend.keychain &&
            _profileSecretStoreOverride == null) {
          AsrSecretProbe probe;
          try {
            probe = await store.probe();
          } catch (error) {
            probe = AsrSecretProbe.unavailable('$error');
          }
          if (!probe.available) {
            store = await resolveAsrSecretBundleStore(
              profileId: updated.id,
              override: _profileSecretStoreOverride,
              keychainChannel: _keychainChannel,
              probeTimeout: _keychainProbeTimeout,
              memoryStore: _profileMemoryStores.putIfAbsent(
                updated.id,
                MemoryAsrSecretBundleStore.new,
              ),
              log: (message) =>
                  _log('[ASR] secret backend fallback: $message'),
            );
            updated = updated.copyWith(
              secretRef: _scopedRefForBackend(updated.id, store.backend),
            );
          }
        }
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
        if (parsed.profileId != updated.id) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.configFailed,
            message: l.settingsAsrProfileInvalidId,
            document: _profilesDocument,
            profile: updated,
          );
        }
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
      final currentFiltered = current.bundle.filteredTo(allowed);
      if (!adapter.secretSchema.isComplete(updated, currentFiltered)) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.missingCredentials,
          message: l.settingsAsrProfileCredentialMissing,
          document: _profilesDocument,
          profile: updated,
        );
      }
      updated = updated.copyWith(
        secretRef: _mergeSecretRef(existing.secretRef, updated.secretRef),
      );
    } else {
      // New profile without any credentials: only valid when schema requires
      // none (e.g. local inference or an explicit no-auth OpenAI-compatible
      // endpoint).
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
    if (!AsrSecretRefs.isValidForProfile(updated.secretRef, updated.id)) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: l.settingsAsrProfileInvalidId,
        document: _profilesDocument,
        profile: updated,
      );
    }
    if (existing != null &&
        (writeBundle ||
            clearSecret ||
            existing.provider != updated.provider ||
            existing.baseUrl != updated.baseUrl ||
            existing.model != updated.model ||
            existing.language != updated.language ||
            existing.mode != updated.mode ||
            existing.chunkSeconds != updated.chunkSeconds ||
            existing.timeoutMs != updated.timeoutMs ||
            !mapEquals(existing.options, updated.options) ||
            existing.secretRef != updated.secretRef)) {
      // Any critical configuration/credential change invalidates verification.
      updated = updated.copyWith(verifiedAt: null);
    }
    final AsrSecretBackend? keyBackend = writeBundle || clearSecret
        ? store?.backend
        : null;
    final wasRuntimeActive = _runtimeActiveProfile?.id == updated.id;
    final wasActiveLocal =
        wasRuntimeActive &&
        existing != null &&
        AsrLocalEngineProfile.matches(existing);
    final localLaunchChanged =
        wasActiveLocal &&
        (!AsrLocalEngineProfile.matches(updated) ||
            _localEngineLaunchParamsDiffer(existing, updated));
    final tx = await _effectiveProfileTransaction.saveProfile(
      document: _profilesDocument,
      updated: updated,
      bundle: writeBundle ? bundle : null,
      clearSecret: clearSecret && !writeBundle,
      secretStore: store,
    );
    AsrProfilesDocument nextDocument() => _profilesDocument.copyWith(
      profiles: <AsrProfile>[
        for (final p in _profilesDocument.profiles)
          if (p.id == updated.id) updated else p,
        if (existing == null) updated,
      ],
    );
    switch (tx) {
      case AsrProfileTxResult.committed:
      case AsrProfileTxResult.journalClearFailed:
      case AsrProfileTxResult.secretUnconfirmed:
        final next = nextDocument();
        _profilesDocument = next;
        _profileCorrupt = false;
        // A fully committed secret write or clear changes the credential
        // version of the profile's scope. This runs before the non-launch
        // split so an active local-engine key edit is observed across both
        // branches. Failed or unconfirmed transactions do not count here;
        // their resolution bumps once instead.
        if (tx == AsrProfileTxResult.committed &&
            (writeBundle || clearSecret)) {
          _bumpCredentialSerial(_credentialScopeForProfile(updated));
        }
        final localNonLaunchEdit =
            tx == AsrProfileTxResult.committed &&
            wasActiveLocal &&
            AsrLocalEngineProfile.matches(updated) &&
            !localLaunchChanged;
        if (localNonLaunchEdit) {
          final currentRuntime = _localRuntimeProfile;
          if (currentRuntime != null && currentRuntime.id == updated.id) {
            final token = AsrLocalEngineProfile.tokenOf(currentRuntime);
            final mergedOptions = Map<String, Object?>.from(updated.options);
            if (token != null && token.isNotEmpty) {
              mergedOptions[AsrLocalEngineOptions.optionLocalEngineToken] =
                  token;
            }
            _localRuntimeProfile = updated.copyWith(
              baseUrl: currentRuntime.baseUrl,
              options: mergedOptions,
            );
            _endpoint = AsrEndpoint.tryParse(currentRuntime.baseUrl);
          }
          for (final session in _sessions.values) {
            if (session is _ProfileTakeSession) {
              session.updateLocalNonLaunchProfile(updated);
            }
          }
          await _syncLegacySettingsFromProfiles(
            publishHealth: false,
            preserveLocalRuntime: true,
          );
          _profileBlocked = false;
          _secretSavePending = false;
          _saveJournalRecord = null;
          if (!_started) {
            _applyConfiguredHealth();
          }
        } else {
          _invalidateProfileCredentials();
          _resetTransportState();
          _credentialsEpoch++;
          _preparing = null;
          if (localLaunchChanged) {
            await _stopLocalEngineRuntime();
          }
          await _syncLegacySettingsFromProfiles(publishHealth: false);
          if (tx == AsrProfileTxResult.committed) {
            _profileBlocked = false;
            _secretSavePending = false;
            _saveJournalRecord = null;
          } else {
            _profileBlocked = true;
            _secretSavePending = true;
          }
          if (tx == AsrProfileTxResult.committed) {
            if (_started && wasRuntimeActive) {
              await _restartForNewSettings();
            } else if (!_started) {
              _applyConfiguredHealth();
            }
          } else if (_started) {
            await _restartForNewSettings();
          } else {
            _applyConfiguredHealth();
          }
        }
        if (tx == AsrProfileTxResult.journalClearFailed) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.journalClearFailed,
            message: l.settingsAsrProfileJournalFailed,
            document: next,
            profile: updated,
          );
        }
        if (tx == AsrProfileTxResult.secretUnconfirmed) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.secretUnconfirmed,
            message: l.settingsAsrProfileSecretUnconfirmed,
            document: next,
            profile: updated,
          );
        }
        final String savedMessage;
        if (writeBundle) {
          savedMessage = switch (keyBackend) {
            AsrSecretBackend.file => l.asrServiceSavedKeyFile,
            AsrSecretBackend.memory => l.asrServiceSavedKeyMemory,
            _ => l.settingsAsrProfileSaved,
          };
        } else if (clearSecret) {
          savedMessage = keyBackend == null
              ? l.settingsAsrProfileSaved
              : l.asrServiceSavedKeyCleared(keyBackend.label);
        } else {
          savedMessage = l.settingsAsrProfileSaved;
        }
        return AsrProfileSaveResult.ok(
          message: savedMessage,
          document: next,
          profile: updated,
        );
      case AsrProfileTxResult.markFailed:
        await _markProfilesBlockedAndSync();
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.markFailed,
          message: l.settingsAsrProfileJournalFailed,
          document: _profilesDocument,
          profile: updated,
        );
      case AsrProfileTxResult.configFailed:
        await _markProfilesBlockedAndSync();
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: l.asrErrorSaveFailed(l.settingsAsrProfileSaved),
          document: _profilesDocument,
          profile: updated,
        );
      case AsrProfileTxResult.blocked:
        await _markProfilesBlockedAndSync();
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.blocked,
          message: l.settingsAsrProfileBlocked,
          document: _profilesDocument,
          profile: updated,
        );
    }
  }

  Future<void> _markProfilesBlockedAndSync() async {
    _invalidateProfileCredentials();
    _resetTransportState();
    _credentialsEpoch++;
    _preparing = null;
    await _syncLegacySettingsFromProfiles(publishHealth: false);
    // Only assert blocked when a durable pending journal exists on disk (or
    // its existence cannot be determined). A pre-secret configFailed that
    // cleanly cleared its journal leaves nothing unconfirmed.
    var journalExists = false;
    try {
      journalExists = await _saveJournal.exists();
    } catch (_) {
      journalExists = true;
    }
    _profileBlocked = journalExists;
    _secretSavePending = journalExists;
    if (!journalExists) _saveJournalRecord = null;
    if (_started) {
      await _restartForNewSettings();
    } else {
      _applyConfiguredHealth();
    }
  }

  Future<void> _reloadProfilesAfterResolution() async {
    try {
      final document = await _effectiveProfileStore.load();
      _profilesDocument = document;
      _profileUnsupportedSchema = document.unsupportedSchema;
      _profileCorrupt = document.corrupt;
    } catch (_) {
      // Keep the in-memory snapshot; the journal is already resolved.
    }
  }

  /// User-initiated retry for a blocked profile transaction. Replays the
  /// credential operation when possible (clear/delete roll forward; write
  /// rewrites the still-readable credential bundle).
  Future<AsrProfileSaveResult> retryPendingProfileTransaction() async {
    if (!profilesEnabled) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: AppL10n.current.settingsAsrErrorUnknown,
        document: _profilesDocument,
      );
    }
    final l = AppL10n.current;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (!_profileBlocked && !_secretSavePending) {
      return AsrProfileSaveResult.ok(
        message: l.settingsAsrProfileNoPending,
        document: _profilesDocument,
      );
    }
    AsrSecretSaveRecord? record;
    try {
      record = await _saveJournal.read();
    } catch (_) {
      record = null;
    }
    if (record == null) {
      // In-memory fail-closed state without a durable marker (for example a
      // pre-mark config failure): acknowledge and reload the on-disk state.
      _profileBlocked = false;
      _secretSavePending = false;
      _saveJournalRecord = null;
      await _reloadProfilesAfterResolution();
      _invalidateProfileCredentials();
      _resetTransportState();
      _credentialsEpoch++;
      _preparing = null;
      await _syncLegacySettingsFromProfiles(publishHealth: false);
      if (_started) {
        if (_runtimeActiveProfile == null) {
          await stop();
          _applyConfiguredHealth();
        } else {
          await _restartForNewSettings();
        }
      } else {
        _applyConfiguredHealth();
      }
      return AsrProfileSaveResult.ok(
        message: l.settingsAsrProfileNoPending,
        document: _profilesDocument,
      );
    }
    _saveJournalRecord = record;
    if (!record.isV2 || record.profileId == null) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.blocked,
        message: l.settingsAsrProfileBlocked,
        document: _profilesDocument,
      );
    }
    if (record.isDelete || record.isClear) {
      final recovered = await _effectiveProfileTransaction.recoverPending(
        secretStoreResolver: (profileId, targetRef) => _bundleStoreForRefNow(
          targetRef,
          profileId: profileId,
          forWrite: true,
        ),
      );
      if (recovered == AsrProfileTxResult.committed) {
        await _reloadProfilesAfterResolution();
        // Applying or restoring a pending clear changes the credential state
        // of the profile row that is current after the reload. A pending
        // delete already bumped when the deletion settled.
        if (record.isClear) {
          _bumpCredentialSerialForProfileId(record.profileId);
        }
        _profileBlocked = false;
        _secretSavePending = false;
        _saveJournalRecord = null;
        _profileCorrupt = false;
        _invalidateProfileCredentials();
        _resetTransportState();
        _credentialsEpoch++;
        _preparing = null;
        await _syncLegacySettingsFromProfiles(publishHealth: false);
        if (_started) {
          if (_runtimeActiveProfile == null) {
            await stop();
            _applyConfiguredHealth();
          } else {
            await _restartForNewSettings();
          }
        } else {
          _applyConfiguredHealth();
        }
        return AsrProfileSaveResult.ok(
          message: l.settingsAsrProfileSaved,
          document: _profilesDocument,
        );
      }
      _profileBlocked = true;
      _secretSavePending = true;
      return _profileTxFailureResult(recovered);
    }
    if (record.isWrite) {
      final profile = _profilesDocument.profileById(record.profileId);
      if (profile == null) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.blocked,
          message: l.settingsAsrProfileBlocked,
          document: _profilesDocument,
          profile: null,
        );
      }
      final current = await _readBundleForProfile(profile);
      if (current.error != null || current.bundle.isEmpty) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.secretUnconfirmed,
          message: l.settingsAsrProfileSecretUnconfirmed,
          document: _profilesDocument,
          profile: profile,
        );
      }
      return saveProfile(
        profile: profile,
        secretFields: current.bundle,
        keepExistingSecret: false,
      );
    }
    return AsrProfileSaveResult.error(
      failure: AsrProfileSaveFailure.blocked,
      message: l.settingsAsrProfileBlocked,
      document: _profilesDocument,
    );
  }

  /// Explicitly discards an unconfirmed transaction. Pending write markers are
  /// dropped; clear/delete markers roll forward (deleting the scoped
  /// credential) before clearing, so no orphaned secret is left behind.
  Future<AsrProfileSaveResult> discardPendingProfileTransaction() async {
    if (!profilesEnabled) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: AppL10n.current.settingsAsrErrorUnknown,
        document: _profilesDocument,
      );
    }
    final l = AppL10n.current;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (!_profileBlocked && !_secretSavePending) {
      return AsrProfileSaveResult.ok(
        message: l.settingsAsrProfileDiscarded,
        document: _profilesDocument,
      );
    }
    AsrSecretSaveRecord? record;
    try {
      record = await _saveJournal.read();
    } catch (_) {
      record = null;
    }
    if (record == null) {
      _profileBlocked = false;
      _secretSavePending = false;
      _saveJournalRecord = null;
      await _reloadProfilesAfterResolution();
      _invalidateProfileCredentials();
      _resetTransportState();
      _credentialsEpoch++;
      _preparing = null;
      await _syncLegacySettingsFromProfiles(publishHealth: false);
      if (_started) {
        if (_runtimeActiveProfile == null) {
          await stop();
          _applyConfiguredHealth();
        } else {
          await _restartForNewSettings();
        }
      } else {
        _applyConfiguredHealth();
      }
      return AsrProfileSaveResult.ok(
        message: l.settingsAsrProfileDiscarded,
        document: _profilesDocument,
      );
    }
    if (!record.isV2 || record.profileId == null) {
      // Explicit discard clears a v1/corrupt/mismatched marker via the
      // transaction (no credential write is attempted for v1 markers).
      _saveJournalRecord = record;
      final discarded = await _effectiveProfileTransaction.discardPending(
        secretStoreResolver: (profileId, targetRef) => _bundleStoreForRefNow(
          targetRef,
          profileId: profileId,
          forWrite: true,
        ),
      );
      if (discarded == AsrProfileTxResult.committed) {
        await _reloadProfilesAfterResolution();
        _profileBlocked = false;
        _secretSavePending = false;
        _saveJournalRecord = null;
        _invalidateProfileCredentials();
        _resetTransportState();
        _credentialsEpoch++;
        _preparing = null;
        await _syncLegacySettingsFromProfiles(publishHealth: false);
        if (_started) {
          if (_runtimeActiveProfile == null) {
            await stop();
            _applyConfiguredHealth();
          } else {
            await _restartForNewSettings();
          }
        } else {
          _applyConfiguredHealth();
        }
        return AsrProfileSaveResult.ok(
          message: l.settingsAsrProfileDiscarded,
          document: _profilesDocument,
        );
      }
      _profileBlocked = true;
      _secretSavePending = true;
      return _profileTxFailureResult(discarded);
    }
    _saveJournalRecord = record;
    final discarded = await _effectiveProfileTransaction.discardPending(
      secretStoreResolver: (profileId, targetRef) => _bundleStoreForRefNow(
        targetRef,
        profileId: profileId,
        forWrite: true,
      ),
    );
    if (discarded == AsrProfileTxResult.committed) {
      await _reloadProfilesAfterResolution();
      // Discarding applies or restores the pending credential operation of
      // the profile row that is current after the reload; count it once.
      _bumpCredentialSerialForProfileId(record.profileId);
      _profileBlocked = false;
      _secretSavePending = false;
      _saveJournalRecord = null;
      _profileCorrupt = false;
      _invalidateProfileCredentials();
      _resetTransportState();
      _credentialsEpoch++;
      _preparing = null;
      await _syncLegacySettingsFromProfiles(publishHealth: false);
      if (_started) {
        if (_runtimeActiveProfile == null) {
          await stop();
          _applyConfiguredHealth();
        } else {
          await _restartForNewSettings();
        }
      } else {
        _applyConfiguredHealth();
      }
      return AsrProfileSaveResult.ok(
        message: l.settingsAsrProfileDiscarded,
        document: _profilesDocument,
      );
    }
    _profileBlocked = true;
    _secretSavePending = true;
    return _profileTxFailureResult(discarded);
  }

  AsrProfileSaveResult _profileTxFailureResult(AsrProfileTxResult tx) {
    final l = AppL10n.current;
    final failure = switch (tx) {
      AsrProfileTxResult.markFailed => AsrProfileSaveFailure.markFailed,
      AsrProfileTxResult.configFailed => AsrProfileSaveFailure.configFailed,
      AsrProfileTxResult.secretUnconfirmed =>
        AsrProfileSaveFailure.secretUnconfirmed,
      AsrProfileTxResult.journalClearFailed =>
        AsrProfileSaveFailure.journalClearFailed,
      _ => AsrProfileSaveFailure.blocked,
    };
    final message = switch (failure) {
      AsrProfileSaveFailure.markFailed ||
      AsrProfileSaveFailure.journalClearFailed =>
        l.settingsAsrProfileJournalFailed,
      AsrProfileSaveFailure.configFailed => l.asrErrorSaveFailed(
        l.settingsAsrProfileSaved,
      ),
      AsrProfileSaveFailure.secretUnconfirmed =>
        l.settingsAsrProfileSecretUnconfirmed,
      _ => l.settingsAsrProfileBlocked,
    };
    return AsrProfileSaveResult.error(
      failure: failure,
      message: message,
      document: _profilesDocument,
    );
  }

  AsrProfileSaveResult _profileTxFailureResultWithProfile(
    AsrProfileTxResult tx,
    AsrProfile profile,
  ) {
    final base = _profileTxFailureResult(tx);
    return AsrProfileSaveResult.error(
      failure: base.failure,
      message: base.message,
      document: base.document,
      profile: profile,
    );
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
    final l = AppL10n.current;
    if (_profileUnsupportedSchema) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.unsupportedSchema,
        message: l.settingsAsrProfileUnsupportedSchema,
        document: _profilesDocument,
      );
    }
    if (_profileCorrupt) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.configFailed,
        message: l.settingsAsrProfileCorrupt,
        document: _profilesDocument,
      );
    }
    if (_profileBlocked || _secretSavePending) {
      return AsrProfileSaveResult.error(
        failure: AsrProfileSaveFailure.blocked,
        message: l.settingsAsrProfileBlocked,
        document: _profilesDocument,
      );
    }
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

  /// Marks the saved profile verified only when [testedDraft] equals the saved
  /// configuration, the stored credential read fresh matches
  /// [testedCredentialFingerprint] and [stillCurrent] (when given) reports the
  /// response current after every await. Returns null without writing when any
  /// check fails; the log carries a category only.
  Future<AsrProfileSaveResult?> markProfileVerifiedFromTest(
    AsrProfile testedDraft, {
    required String testedCredentialFingerprint,
    bool Function()? stillCurrent,
  }) async {
    bool staleNow() => stillCurrent != null && !stillCurrent();
    void skip(String category) =>
        _log('[ASR] profile verification skipped: category=$category');
    if (!profilesEnabled) return null;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (staleNow()) return null;
    final existing = _profilesDocument.profileById(testedDraft.id);
    if (existing == null || !asrProfileMatchesSaved(testedDraft, existing)) {
      skip('config');
      return null;
    }
    final fresh = await _readBundleForProfile(existing);
    if (staleNow()) return null;
    if (fresh.error != null) {
      skip('credential');
      return null;
    }
    final current = _profilesDocument.profileById(testedDraft.id);
    if (current == null || !asrProfileMatchesSaved(testedDraft, current)) {
      skip('config');
      return null;
    }
    if (existing.secretRef != current.secretRef) {
      skip('credential');
      return null;
    }
    final adapter = AsrProviderRegistry.byId(current.provider);
    if (adapter == null) {
      skip('credential');
      return null;
    }
    final storedNow = fresh.bundle.filteredTo(
      adapter.secretSchema.allowedFields(current),
    );
    if (asrCredentialFingerprint(storedNow) != testedCredentialFingerprint) {
      skip('credential');
      return null;
    }
    return markProfileVerified(current.id);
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
    if (_profileBlocked || _secretSavePending) {
      var journalExists = true;
      try {
        journalExists = await _saveJournal.exists();
      } catch (_) {
        journalExists = true;
      }
      if (!journalExists) {
        _profileBlocked = false;
        _secretSavePending = false;
        _saveJournalRecord = null;
      }
    }
    if (_profileBlocked || _secretSavePending) {
      AsrSecretSaveRecord? pending;
      try {
        pending = await _saveJournal.read();
      } catch (_) {
        pending = null;
      }
      if (pending != null) _saveJournalRecord = pending;
      // Deleting the profile that owns the pending v2 marker is a valid
      // recovery path; other profiles' markers must not be overwritten.
      if (pending == null || !pending.isV2 || pending.profileId != profileId) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.blocked,
          message: l.settingsAsrProfileBlocked,
          document: _profilesDocument,
        );
      }
    }
    final wasRuntimeActive = _runtimeActiveProfile?.id == profileId;
    final previousActive = _profilesDocument.activeProfileId;
    final stores = <AsrSecretBundleStore>[];
    final scoped = AsrSecretRefs.parseScoped(existing.secretRef);
    if (scoped != null) {
      if (scoped.profileId != profileId) {
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: l.settingsAsrProfileInvalidId,
          document: _profilesDocument,
        );
      }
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
    AsrProfilesDocument nextDocument() => _profilesDocument.copyWith(
      profiles: <AsrProfile>[
        for (final p in _profilesDocument.profiles)
          if (p.id != profileId) p,
      ],
      clearActiveProfileId: _profilesDocument.activeProfileId == profileId,
    );
    switch (tx) {
      case AsrProfileTxResult.committed:
      case AsrProfileTxResult.journalClearFailed:
      case AsrProfileTxResult.secretUnconfirmed:
        final next = nextDocument();
        _profilesDocument = next;
        _profileCorrupt = false;
        // The deleted profile's scope keeps its version entry (never removed)
        // so a same-id recreation starts from an incremented version. All
        // three settled outcomes applied the deletion on disk.
        _bumpCredentialSerial(_credentialScopeForProfile(existing));
        if (profileId == AsrProfileStoreLimits.legacyProfileId) {
          _profileMigrationFallback = false;
        }
        if (previousActive == profileId && _lastProfileId == profileId) {
          _lastProfileId = next.profiles.isEmpty
              ? null
              : next.profiles.first.id;
        }
        _invalidateProfileCredentials();
        _resetTransportState();
        _credentialsEpoch++;
        _preparing = null;
        if (AsrLocalEngineProfile.matches(existing)) {
          await _stopLocalEngineRuntime();
        }
        if (_started && wasRuntimeActive) {
          await stop();
        }
        await _syncLegacySettingsFromProfiles(publishHealth: false);
        _profileBlocked = tx != AsrProfileTxResult.committed;
        _secretSavePending = _profileBlocked;
        if (tx == AsrProfileTxResult.committed) {
          _saveJournalRecord = null;
        }
        if (tx != AsrProfileTxResult.committed && _started) {
          await _restartForNewSettings();
        } else if (!_started) {
          _applyConfiguredHealth();
        }
        if (tx == AsrProfileTxResult.journalClearFailed) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.journalClearFailed,
            message: l.settingsAsrProfileJournalFailed,
            document: next,
          );
        }
        if (tx == AsrProfileTxResult.secretUnconfirmed) {
          return AsrProfileSaveResult.error(
            failure: AsrProfileSaveFailure.secretUnconfirmed,
            message: l.settingsAsrProfileSecretUnconfirmed,
            document: next,
          );
        }
        return AsrProfileSaveResult.ok(
          message: l.settingsAsrProfileDeleted,
          document: next,
        );
      case AsrProfileTxResult.markFailed:
        await _markProfilesBlockedAndSync();
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.markFailed,
          message: l.settingsAsrProfileJournalFailed,
          document: _profilesDocument,
        );
      case AsrProfileTxResult.configFailed:
        await _markProfilesBlockedAndSync();
        return AsrProfileSaveResult.error(
          failure: AsrProfileSaveFailure.configFailed,
          message: l.asrErrorSaveFailed(l.settingsAsrProfileNotFound),
          document: _profilesDocument,
        );
      case AsrProfileTxResult.blocked:
        await _markProfilesBlockedAndSync();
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

  /// Returns null outcome when the legacy transport path should continue,
  /// otherwise a terminal preparation outcome for the active profile. When a
  /// local engine profile was resolved, [localEndpoint] carries the runtime
  /// loopback endpoint so `_doPrepare` never depends on `_endpoint` surviving
  /// a concurrent profile sync.
  Future<({_Preparation? outcome, AsrEndpoint? localEndpoint})>
  _prepareProfileRuntime(int epoch) async {
    if (!profilesEnabled) return (outcome: null, localEndpoint: null);
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    final l = AppL10n.current;
    if (_profileUnsupportedSchema) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrProfileUnsupportedSchema,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    if (_profileCorrupt) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrProfileCorrupt,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    if (_profileBlocked) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrProfileBlocked,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    if (_secretSavePending) {
      return (
        outcome: _Preparation.fail(
          l.asrSecretKeyStateUnconfirmed,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    final profile = _runtimeActiveProfile;
    if (profile == null) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrErrorNotConfigured,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    final profileId = profile.id;
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter == null) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrErrorNotConfigured,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    if (adapter.capabilities.requiresBaseUrl &&
        profile.baseUrl.trim().isEmpty) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrErrorNotConfigured,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    final secret = await _readBundleForProfile(profile, useCache: true);
    if (_runtimeActiveProfile?.id != profileId ||
        _credentialsBlocked(epoch) != null) {
      return (
        outcome: _Preparation.fail(
          l.asrSecretKeyStateUnconfirmed,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    if (secret.error != null) {
      return (
        outcome: _Preparation.fail(secret.error!, configError: true),
        localEndpoint: null,
      );
    }
    if (!adapter.secretSchema.isComplete(profile, secret.bundle)) {
      return (
        outcome: _Preparation.fail(
          l.settingsAsrProfileCredentialMissing,
          configError: true,
        ),
        localEndpoint: null,
      );
    }
    AsrEndpoint? localEndpoint;
    if (AsrLocalEngineProfile.matches(profile)) {
      final resolution = await _resolveLocalEngineProfile(profile);
      if (_runtimeActiveProfile?.id != profileId ||
          _credentialsBlocked(epoch) != null) {
        return (
          outcome: _Preparation.fail(
            l.asrSecretKeyStateUnconfirmed,
            configError: true,
          ),
          localEndpoint: null,
        );
      }
      if (!resolution.ok) {
        _localRuntimeProfile = null;
        _endpoint = null;
        final key = resolution.failureKey!;
        final rendered = _renderAsrErrorKey(key);
        return (
          outcome: _Preparation.fail(
            rendered.isEmpty ? l.settingsAsrErrorUnknown : rendered,
            configError: key == AsrErrorKeys.localModelMissing,
          ),
          localEndpoint: null,
        );
      }
      final runtimeProfile = resolution.profile!;
      localEndpoint = AsrEndpoint.tryParse(runtimeProfile.baseUrl);
      if (localEndpoint == null) {
        _localRuntimeProfile = null;
        _endpoint = null;
        return (
          outcome: _Preparation.fail(
            _renderAsrErrorKey(AsrErrorKeys.localEngineStartFailed),
            configError: false,
          ),
          localEndpoint: null,
        );
      }
      _localRuntimeProfile = runtimeProfile;
      _endpoint = localEndpoint;
    }
    if (adapter.plan(profile) == AsrPreparationPlan.none) {
      if (_credentialsBlocked(epoch) != null) {
        return (
          outcome: _credentialsBlocked(epoch)!,
          localEndpoint: localEndpoint,
        );
      }
      _transport = _profileTransportFor(profile, adapter);
      _transportPrepared = true;
      _transportNote = null;
      return (outcome: const _Preparation.ok(), localEndpoint: localEndpoint);
    }
    // Health/models plans continue through the legacy HTTP probe. Cache the
    // bundle so _ensureKey uses the profile's scoped credentials.
    _profileSecretCache = secret.bundle;
    _profileSecretCacheKey = '${profile.id}|${profile.secretRef ?? ''}';
    _profileSecretCacheError = null;
    return (outcome: null, localEndpoint: localEndpoint);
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
    if (_secretSavePending) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = AppL10n.current.asrSecretKeyStateUnconfirmed;
      return _apiKeyError;
    }
    final adapter = AsrProviderRegistry.byId(profile.provider);
    if (adapter != null &&
        adapter.secretSchema.resolveModeName(profile) ==
            AsrSecretSchema.authModeNone) {
      _apiKey = null;
      _apiKeyLoaded = true;
      _apiKeyError = null;
      return null;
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
      final required =
          adapter?.secretSchema.requiredFields(profile) ?? const <String>{};
      if (required.contains(AsrSecretFields.apiKey)) {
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
  Future<void> _syncCompatProfileFromLegacy(
    AsrSettings settings, {
    Map<String, Object?>? profileOptions,
  }) async {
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
      final provider = settings.protocol == AsrApiProtocol.inference
          ? AsrProviderIds.inference
          : AsrProviderIds.openAi;
      final noKey = settings.apiKeyRef == null || settings.apiKeyRef!.isEmpty;
      final legacyOptions = <String, Object?>{};
      if (provider == AsrProviderIds.openAi) {
        _copyLegacyPresetOptions(legacyOptions, profileOptions);
        if (noKey) {
          legacyOptions[AsrSecretSchema.authModeOption] =
              AsrSecretSchema.authModeNone;
        } else {
          legacyOptions.remove(AsrSecretSchema.authModeOption);
        }
      }
      profile = AsrProfile(
        id: legacyId,
        label: provider == AsrProviderIds.inference
            ? AsrProviderIds.inference
            : 'OpenAI',
        provider: provider,
        baseUrl: settings.baseUrl,
        model: settings.model,
        language: settings.language,
        mode: settings.protocol == AsrApiProtocol.inference
            ? AsrMode.batch
            : settings.mode,
        chunkSeconds: settings.chunkSeconds,
        timeoutMs: settings.timeoutMs,
        options: legacyOptions,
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
    final noKey = settings.apiKeyRef == null || settings.apiKeyRef!.isEmpty;
    final options = <String, Object?>{...profile.options};
    if (profile.provider == AsrProviderIds.openAi) {
      _copyLegacyPresetOptions(options, profileOptions);
      if (noKey) {
        options[AsrSecretSchema.authModeOption] = AsrSecretSchema.authModeNone;
      } else if (options[AsrSecretSchema.authModeOption] ==
          AsrSecretSchema.authModeNone) {
        options.remove(AsrSecretSchema.authModeOption);
      }
    }
    final secretRef = profile.id == AsrProfileStoreLimits.legacyProfileId
        ? switch (settings.apiKeyRef) {
            AsrSettings.apiKeyRefKeychain => AsrSecretRefs.legacyKeychain,
            AsrSettings.apiKeyRefFile => AsrSecretRefs.legacyFile,
            _ => null,
          }
        : profile.secretRef;
    final nextMode = settings.protocol == AsrApiProtocol.inference
        ? AsrMode.batch
        : settings.mode;
    final changed =
        profile.baseUrl != settings.baseUrl ||
        profile.model != settings.model ||
        profile.language != settings.language ||
        profile.mode != nextMode ||
        profile.chunkSeconds != settings.chunkSeconds ||
        profile.timeoutMs != settings.timeoutMs ||
        !mapEquals(profile.options, options);
    final nextProfile = AsrProfile(
      id: profile.id,
      label: profile.label,
      provider: profile.provider,
      baseUrl: settings.baseUrl,
      model: settings.model,
      language: settings.language,
      mode: nextMode,
      chunkSeconds: settings.chunkSeconds,
      timeoutMs: settings.timeoutMs,
      options: options,
      secretRef: secretRef,
      verifiedAt: changed ? null : profile.verifiedAt,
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

  /// Copies non-secret preset options (field profile / language field) from
  /// the legacy quick-fill form into the compatible profile row.
  void _copyLegacyPresetOptions(
    Map<String, Object?> target,
    Map<String, Object?>? source,
  ) {
    if (source == null) return;
    for (final key in const <String>['fieldProfile', 'languageField']) {
      final value = source[key];
      if (value is String && value.isNotEmpty) {
        target[key] = value;
      }
    }
  }

  /// Profile-mode counterpart of legacy setEnabled: persists `autoTranscribe`
  /// independently of `activeProfileId` without network traffic.
  Future<bool> _applyProfileEnabled(bool enabled) async {
    if (!profilesEnabled) return false;
    if (!_profilesLoaded) await loadProfiles(publishHealth: false);
    if (_profileUnsupportedSchema || _profileCorrupt) {
      _lastEnabledSaveFailed = true;
      return true;
    }
    if (_profileBlocked || _secretSavePending) {
      if (enabled) {
        _lastEnabledSaveFailed = true;
        return true;
      }
      // Turning transcription off only clears runtime state; the blocked
      // document is not rewritten until the pending transaction is resolved.
      _lastEnabledSaveFailed = false;
      if (_settings.enabled) {
        _settings = _settings.copyWith(enabled: false);
        _settingsLoaded = true;
      }
      return true;
    }
    var targetActiveId = _profilesDocument.activeProfileId;
    var promotedLegacyFallback = false;
    if (enabled && targetActiveId == null && _profileMigrationFallback) {
      final legacy = _profilesDocument.profileById(
        AsrProfileStoreLimits.legacyProfileId,
      );
      if (legacy != null) {
        targetActiveId = legacy.id;
        promotedLegacyFallback = true;
      }
    }
    if (enabled && targetActiveId == null) {
      // No active profile (Mode is Off or empty): same no-op as legacy
      // unconfigured setting; never resurrect a profile out of Off mode.
      _lastEnabledSaveFailed = false;
      return true;
    }
    final previousActive = _runtimeActiveProfile;
    final next = _profilesDocument.copyWith(
      activeProfileId: targetActiveId,
      clearActiveProfileId: targetActiveId == null,
      autoTranscribe: enabled,
    );
    final docChanged =
        next.activeProfileId != _profilesDocument.activeProfileId ||
        next.autoTranscribe != _profilesDocument.autoTranscribe;
    if (!docChanged) {
      _lastEnabledSaveFailed = false;
      if (!enabled &&
          _sessions.isEmpty &&
          previousActive != null &&
          AsrLocalEngineProfile.matches(previousActive)) {
        await _stopLocalEngineRuntime();
      }
      final same = _runtimeActiveProfile;
      if (same != null) {
        _settings = _settingsFromProfile(
          same,
          enabled:
              _profilesDocument.activeProfileId == same.id &&
              _profilesDocument.autoTranscribe,
        );
        _settingsLoaded = true;
        _endpoint = AsrLocalEngineProfile.matches(same)
            ? _runtimeLocalEngineEndpointFor(same)
            : AsrEndpoint.tryParse(_settings.baseUrl);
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
    final activeChanged =
        next.activeProfileId != _profilesDocument.activeProfileId;
    _profilesDocument = next;
    if (promotedLegacyFallback) {
      _profileMigrationFallback = false;
    }
    if (!enabled &&
        _sessions.isEmpty &&
        previousActive != null &&
        AsrLocalEngineProfile.matches(previousActive)) {
      await _stopLocalEngineRuntime();
    }
    if (targetActiveId != null) _lastProfileId = targetActiveId;
    _lastEnabledSaveFailed = false;
    final profile = _runtimeActiveProfile;
    if (profile != null) {
      _settings = _settingsFromProfile(
        profile,
        enabled:
            _profilesDocument.activeProfileId == profile.id &&
            _profilesDocument.autoTranscribe,
      );
      _settingsLoaded = true;
      _endpoint = AsrLocalEngineProfile.matches(profile)
          ? _runtimeLocalEngineEndpointFor(profile)
          : AsrEndpoint.tryParse(_settings.baseUrl);
    } else {
      _settings = const AsrSettings();
      _settingsLoaded = true;
      _endpoint = null;
    }
    if (activeChanged) {
      _invalidateProfileCredentials();
      _resetTransportState();
      _credentialsEpoch++;
      _preparing = null;
    }
    return true;
  }
}
