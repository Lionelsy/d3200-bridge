part of '../asr_service.dart';

extension _AsrServiceSettingsCredentials on AsrService {
  Future<AsrSettings> _loadSettings({required bool publishHealth}) async {
    AsrSettings loaded;
    try {
      loaded = await _settingsLoader();
    } catch (error) {
      _log(
        '[ASR] settings load failed: '
        '${redactAsrSecretText('$error', secret: _apiKey)}',
      );
      loaded = const AsrSettings();
    }
    final changed = loaded != _settings;
    _settings = loaded;
    _settingsLoaded = true;
    _endpoint = AsrEndpoint.tryParse(loaded.baseUrl);
    if (changed) {
      // The persisted ref may now point at a different backend (or none). A
      // cached plaintext key from the previous configuration must not be
      // handed to a later take before `_ensureKey` re-reads the new ref.
      _apiKey = null;
      _apiKeyLoaded = false;
      _apiKeyError = null;
      _transportPrepared = false;
      _transport = _Transport.none;
      _autoDowngradeToBatch = false;
      _transportNote = null;
    }
    final wasPending = _secretSavePending;
    final journalRecord = await _saveJournal.read();
    _saveJournalRecord = journalRecord;
    _secretSavePending = journalRecord != null;
    if (_secretSavePending) {
      // A save is unresolved. Never keep a credential that the persisted
      // settings may no longer describe; the next save must supply it again.
      _apiKey = null;
      _apiKeyLoaded = false;
      _apiKeyError = null;
    }
    if (_secretSavePending && !wasPending) {
      _log(
        '[ASR] pending secret-save marker found; preparation stays blocked '
        'until settings are saved again with a key operation',
      );
    }
    if (publishHealth && !_started && !_shuttingDown) {
      _applyConfiguredHealth();
    }
    return loaded;
  }

  Future<void> _applyEnabledLocked(bool enabled) async {
    final next = _settings.copyWith(enabled: enabled && _settings.hasBaseUrl);
    if (next == _settings) {
      _lastEnabledSaveFailed = false;
      return;
    }
    try {
      await _settingsSaver(next);
    } catch (error) {
      _lastEnabledSaveFailed = true;
      _log(
        '[ASR] enabled save failed: '
        '${redactAsrSecretText('$error', secret: _apiKey)}',
      );
      return;
    }
    _lastEnabledSaveFailed = false;
    _settings = next;
  }

  void _enqueueSettingsJob(_SettingsJob job) {
    if (_settingsApplyBusy) {
      _settingsApplyQueue.add(job);
    } else {
      _settingsApplyBusy = true;
      unawaited(_runSettingsJob(job));
    }
  }

  Future<void> _runSettingsJob(_SettingsJob job) async {
    try {
      if (job.kind == _SettingsJobKind.enabled) {
        if (profilesEnabled) {
          await _applyProfileEnabled(job.enabled!);
        } else {
          await _applyEnabledLocked(job.enabled!);
        }
        job.completeEnabled();
      } else {
        final result = await _applySettingsLocked(
          job.candidate!,
          apiKey: job.apiKey,
          clearKey: job.clearKey,
          enabledOverride: job.enabledOverride,
          profileOptions: job.profileOptions,
        );
        job.complete(result);
      }
    } catch (error, stackTrace) {
      if (job.kind == _SettingsJobKind.enabled) {
        _lastEnabledSaveFailed = true;
        _log(
          '[ASR] enabled save failed: '
          '${redactAsrSecretText('$error', secret: _apiKey)}',
        );
        job.completeEnabled();
      } else {
        job.completeError(error, stackTrace);
      }
    } finally {
      if (job.kind == _SettingsJobKind.enabled && _pendingToggleCount > 0) {
        _pendingToggleCount--;
      }
      _settingsApplyBusy = false;
      if (_settingsApplyQueue.isNotEmpty) {
        final next = _settingsApplyQueue.removeFirst();
        _settingsApplyBusy = true;
        unawaited(_runSettingsJob(next));
      }
    }
  }

  /// The store selected by `apiKeyRef`; an explicit test override always wins.
  Future<AsrSecretStore> _storeForRef(String ref) async {
    final override = _secretStoreOverride;
    if (override != null) return override;
    final cached = _secretStore;
    if (cached != null && _secretStoreRef == ref) return cached;
    final store = storeForSecretRef(
      ref,
      keychainChannel: _keychainChannel,
      probeTimeout: _keychainProbeTimeout,
      fileStore: _fileStore,
      memoryStore: _memoryStore,
    );
    if (store == null) {
      // _ensureKey validates refs before calling this; keep it fail-closed.
      throw StateError('unsupported apiKeyRef: $ref');
    }
    _secretStore = store;
    _secretStoreRef = ref;
    return store;
  }

  /// Store for writing a fresh key: the ref backend when usable, otherwise the
  /// Keychain → 0600 file → memory availability chain (the ref is then updated
  /// to the backend that actually accepted the key).
  Future<AsrSecretStore> _openStoreForWrite(String? ref) async {
    final override = _secretStoreOverride;
    if (override != null) return override;
    if (ref != null && ref.isNotEmpty) {
      final preferred = storeForSecretRef(
        ref,
        keychainChannel: _keychainChannel,
        probeTimeout: _keychainProbeTimeout,
        fileStore: _fileStore,
        memoryStore: _memoryStore,
      );
      if (preferred != null) {
        final probe = await preferred.probe();
        if (probe.available) return preferred;
        _log(
          '[ASR] apiKeyRef=$ref 后端不可用：${probe.reason ?? "unknown"}；'
          '改用可用性顺序保存',
        );
      }
    }
    return resolveAsrSecretStore(
      keychainChannel: _keychainChannel,
      probeTimeout: _keychainProbeTimeout,
      fileStore: _fileStore,
      memoryStore: _memoryStore,
      log: _log,
    );
  }

  /// Clears [store], using the optional result-reporting capability when the
  /// backend supports it. Best-effort stores keep their historical contract.
  Future<bool> _deleteSecret(AsrSecretStore store) async {
    if (store is AsrSecretStoreDeletion) {
      return (store as AsrSecretStoreDeletion).deleteWithResult();
    }
    await store.delete();
    return true;
  }

  /// Writes a key, turning an unexpected backend exception into "unconfirmed".
  ///
  /// A `false`/throw here may still mean the value reached the Keychain (the
  /// platform call can time out after `SecItemUpdate`), so callers must keep
  /// the journal and fail closed instead of guessing.
  Future<bool> _writeSecretSafe(AsrSecretStore store, String secret) async {
    try {
      return await store.write(secret);
    } catch (error) {
      _log(
        '[ASR] key write failed (${store.backend.wireName}): '
        '${redactAsrSecretText('$error', secret: secret)}',
      );
      return false;
    }
  }

  /// Clears [store] with the same unconfirmed-means-false contract.
  Future<bool> _deleteSecretSafe(AsrSecretStore store) async {
    try {
      return await _deleteSecret(store);
    } catch (error) {
      _log(
        '[ASR] key clear failed (${store.backend.wireName}): '
        '${redactAsrSecretText('$error', secret: _apiKey)}',
      );
      return false;
    }
  }

  /// Store for clearing: exactly the override or the ref backend. A null ref
  /// (anonymous) means there is nothing this service owns to delete.
  Future<AsrSecretStore?> _openStoreForClear(String? ref) async {
    final override = _secretStoreOverride;
    if (override != null) return override;
    if (ref == null || ref.isEmpty) return null;
    return storeForSecretRef(
      ref,
      keychainChannel: _keychainChannel,
      probeTimeout: _keychainProbeTimeout,
      fileStore: _fileStore,
      memoryStore: _memoryStore,
    );
  }
}
