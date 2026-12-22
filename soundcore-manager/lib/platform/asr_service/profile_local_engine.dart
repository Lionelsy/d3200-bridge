part of '../asr_service.dart';

/// Helpers for the built-in local transcription engine profile.
///
/// The persisted profile stores only `options` (`engine`, `modelId`,
/// `idleTimeoutSeconds`, optional `mirrorUrl`, optional `context`); the runtime
/// base URL and the per-spawn token live on an in-memory copy produced by
/// [_resolveLocalEngineProfile] and are never written back to disk.
abstract final class AsrLocalEngineProfile {
  static const String profileId = AsrLocalEngineOptions.profileId;
  static const String enginePcm2text = AsrLocalEngineOptions.enginePcm2text;

  static bool matches(AsrProfile profile) =>
      profile.provider == AsrProviderIds.inference &&
      profile.optionString(AsrLocalEngineOptions.optionEngine) ==
          AsrLocalEngineOptions.enginePcm2text;

  static String modelIdOf(AsrProfile profile) {
    final raw = profile
        .optionString(AsrLocalEngineOptions.optionModelId)
        ?.trim();
    if (raw == null || raw.isEmpty) {
      return TranscriptionModelCatalog.defaultModelId;
    }
    return raw;
  }

  static bool hasCatalogModel(AsrProfile profile) =>
      TranscriptionModelCatalog.byId(modelIdOf(profile)) != null;

  static int idleTimeoutSecondsOf(AsrProfile profile) {
    final raw = profile.options[AsrLocalEngineOptions.optionIdleTimeoutSeconds];
    int? value;
    if (raw is int) {
      value = raw;
    } else if (raw is num) {
      value = raw.round();
    } else if (raw is String) {
      value = int.tryParse(raw.trim());
    }
    if (value == null) {
      return AsrLocalEngineOptions.defaultIdleTimeoutSeconds;
    }
    return value.clamp(
      AsrLocalEngineOptions.minIdleTimeoutSeconds,
      AsrLocalEngineOptions.maxIdleTimeoutSeconds,
    );
  }

  static String? tokenOf(AsrProfile profile) {
    final value = profile.optionString(
      AsrLocalEngineOptions.optionLocalEngineToken,
    );
    if (value == null || value.isEmpty) return null;
    return value;
  }

  /// Whether the profile's catalog model accepts request/CLI context
  /// (Qwen3-ASR only). Unknown ids fail closed to false.
  static bool supportsContext(AsrProfile profile) {
    final model = TranscriptionModelCatalog.byId(modelIdOf(profile));
    return model?.supportsContext ?? false;
  }

  /// Effective `--context` value for this profile: trimmed profile option,
  /// empty unless the selected model supports context.
  static String contextOf(AsrProfile profile) {
    final raw = profile
        .optionString(AsrLocalEngineOptions.optionContext)
        ?.trim();
    if (raw == null || raw.isEmpty) return '';
    if (!supportsContext(profile)) return '';
    return raw;
  }

  /// All launch-time parameters that require a helper restart when changed.
  /// Switching model is always a restart; context only counts for models
  /// that support it (other families ignore it).
  static bool sameLaunchParams(AsrProfile a, AsrProfile b) =>
      modelIdOf(a) == modelIdOf(b) &&
      idleTimeoutSecondsOf(a) == idleTimeoutSecondsOf(b) &&
      a.language == b.language &&
      contextOf(a) == contextOf(b);
}

class _LocalEngineResolution {
  const _LocalEngineResolution.ok(this.profile, this.token) : failureKey = null;

  const _LocalEngineResolution.failure(this.failureKey)
    : profile = null,
      token = null;

  final AsrProfile? profile;
  final String? token;
  final String? failureKey;

  bool get ok => profile != null;
}

extension _AsrServiceLocalEngine on AsrService {
  TranscriptionModelStore get _localModelStore =>
      _transcriptionModelStoreOverride ?? TranscriptionModelStore.instance;

  TranscriptionEngineService get _localEngineService =>
      _transcriptionEngineServiceOverride ??
      TranscriptionEngineService.instance;

  Future<_LocalEngineResolution> _resolveLocalEngineProfile(
    AsrProfile profile,
  ) async {
    final modelId = AsrLocalEngineProfile.modelIdOf(profile);
    final model = TranscriptionModelCatalog.byId(modelId);
    if (model == null) {
      _log('[ASR] local engine profile names an unknown catalog model');
      return const _LocalEngineResolution.failure(
        AsrErrorKeys.localModelMissing,
      );
    }
    Directory? modelDirectory;
    try {
      modelDirectory = await _localModelStore.readyDirectory(model);
    } catch (_) {
      modelDirectory = null;
    }
    if (modelDirectory == null) {
      _log('[ASR] local engine model is not ready');
      return const _LocalEngineResolution.failure(
        AsrErrorKeys.localModelMissing,
      );
    }
    try {
      final context = AsrLocalEngineProfile.contextOf(profile);
      final endpoint = await _localEngineService
          .ensureReady(
            modelId: model.id,
            modelPath: modelDirectory.path,
            language: profile.language,
            idleTimeoutSeconds: AsrLocalEngineProfile.idleTimeoutSecondsOf(
              profile,
            ),
            context: context.isEmpty ? null : context,
          )
          .timeout(_localEngineReadyTimeout);
      final token = endpoint.token;
      final baseUrl = endpoint.baseUrl.toString();
      if (token.isEmpty || AsrEndpoint.tryParse(baseUrl) == null) {
        return const _LocalEngineResolution.failure(
          AsrErrorKeys.localEngineUnavailable,
        );
      }
      _rememberSecrets(<String>[token]);
      final runtimeProfile = profile.copyWith(
        baseUrl: baseUrl,
        options: <String, Object?>{
          ...profile.options,
          AsrLocalEngineOptions.optionLocalEngineToken: token,
        },
      );
      return _LocalEngineResolution.ok(runtimeProfile, token);
    } on TimeoutException {
      _log('[ASR] local engine ready timeout');
      return const _LocalEngineResolution.failure(
        AsrErrorKeys.localEngineStartFailed,
      );
    } on TranscriptionEngineException catch (error) {
      final key = switch (error.key) {
        AsrErrorKeys.localModelMissing => AsrErrorKeys.localModelMissing,
        AsrErrorKeys.localEngineStartFailed =>
          AsrErrorKeys.localEngineStartFailed,
        _ => AsrErrorKeys.localEngineUnavailable,
      };
      _log('[ASR] local engine unavailable: ${error.key ?? key}');
      return _LocalEngineResolution.failure(key);
    } catch (_) {
      _log('[ASR] local engine request failed');
      return const _LocalEngineResolution.failure(
        AsrErrorKeys.localEngineUnavailable,
      );
    }
  }

  void _adoptLocalEngineRuntime(AsrProfile original, AsrProfile runtime) {
    if (!AsrLocalEngineProfile.matches(original)) return;
    final active = _runtimeActiveProfile;
    if (active == null || active.id != original.id) return;
    if (!AsrLocalEngineProfile.sameLaunchParams(active, original)) return;
    _localRuntimeProfile = runtime;
    _endpoint = AsrEndpoint.tryParse(runtime.baseUrl);
  }

  String? _activeLocalEngineToken() {
    final active = _runtimeActiveProfile;
    if (active == null || !AsrLocalEngineProfile.matches(active)) return null;
    final runtime = _localRuntimeProfile;
    if (runtime == null || runtime.id != active.id) return null;
    if (!AsrLocalEngineProfile.sameLaunchParams(runtime, active)) {
      return null;
    }
    return AsrLocalEngineProfile.tokenOf(runtime);
  }

  AsrEndpoint? _runtimeLocalEngineEndpointFor(AsrProfile profile) {
    final runtime = _localRuntimeProfile;
    if (runtime == null || runtime.id != profile.id) return null;
    if (!AsrLocalEngineProfile.matches(runtime) ||
        !AsrLocalEngineProfile.sameLaunchParams(runtime, profile)) {
      return null;
    }
    return AsrEndpoint.tryParse(runtime.baseUrl);
  }

  Future<void> _stopLocalEngineRuntime() async {
    _localRuntimeProfile = null;
    try {
      await _localEngineService.stop();
    } catch (_) {
      // Stopping the helper must never fail a profile delete.
    }
  }

  void _retainLocalEngineKeepReady() {
    _localEngineKeepReadyCount++;
    if (_localEngineKeepReadyCount == 1) {
      try {
        _localEngineService.setKeepReadyDuringRecording(true);
      } catch (_) {}
    }
  }

  void _releaseLocalEngineKeepReady() {
    if (_localEngineKeepReadyCount <= 0) return;
    _localEngineKeepReadyCount--;
    if (_localEngineKeepReadyCount == 0) {
      try {
        _localEngineService.setKeepReadyDuringRecording(false);
      } catch (_) {}
    }
  }

  bool _localEngineLaunchParamsDiffer(AsrProfile a, AsrProfile b) =>
      !AsrLocalEngineProfile.sameLaunchParams(a, b);

  void _bindLocalEngineHealthHooks() {
    if (_localEngineHealthListener != null || _localEngineModelListener != null) {
      return;
    }
    final engine = _localEngineService;
    final store = _localModelStore;
    _boundLocalEngineService = engine;
    _boundLocalModelStore = store;
    void onEngineHealth() {
      if (engine.health.value.state == TranscriptionEngineState.stopped) {
        _resetLocalEngineHealthAfterRecovery();
      }
    }

    void onModelStates() {
      final active = _runtimeActiveProfile;
      if (active == null || !AsrLocalEngineProfile.matches(active)) return;
      final model = TranscriptionModelCatalog.byId(
        AsrLocalEngineProfile.modelIdOf(active),
      );
      if (model == null) return;
      if (store.stateFor(model.id).status == TranscriptionModelStatus.ready) {
        _resetLocalEngineHealthAfterRecovery();
      }
    }

    _localEngineHealthListener = onEngineHealth;
    _localEngineModelListener = onModelStates;
    engine.health.addListener(onEngineHealth);
    store.addListener(onModelStates);
  }

  void _unbindLocalEngineHealthHooks() {
    final engine = _boundLocalEngineService;
    final store = _boundLocalModelStore;
    final healthListener = _localEngineHealthListener;
    final modelListener = _localEngineModelListener;
    if (engine != null && healthListener != null) {
      engine.health.removeListener(healthListener);
    }
    if (store != null && modelListener != null) {
      store.removeListener(modelListener);
    }
    _boundLocalEngineService = null;
    _boundLocalModelStore = null;
    _localEngineHealthListener = null;
    _localEngineModelListener = null;
  }

  void _resetLocalEngineHealthAfterRecovery() {
    if (_events.isClosed) return;
    final active = _runtimeActiveProfile;
    if (active == null || !AsrLocalEngineProfile.matches(active)) return;
    final health = _health.value;
    if (health != AsrServiceHealth.failed &&
        health != AsrServiceHealth.unavailable) {
      return;
    }
    _setHealth(AsrServiceHealth.stopped);
    _setDetail(
      AppL10n.current.asrHealthAvailable(AppL10n.current.asrConfigModeBatch),
    );
    _log('[ASR] local engine health reset to stopped after recovery');
    if (_pending.isNotEmpty) {
      final queued = _pending.toList(growable: false);
      _pending.clear();
      for (final item in queued) {
        _beginTake(item.token);
      }
    }
  }

  AsrProfile _stripLocalEngineRuntimeOptions(AsrProfile profile) {
    if (!AsrLocalEngineProfile.matches(profile)) return profile;
    final hasToken = profile.options.containsKey(
      AsrLocalEngineOptions.optionLocalEngineToken,
    );
    final hasRuntimeBase = profile.baseUrl.trim().isNotEmpty;
    if (!hasToken && !hasRuntimeBase) return profile;
    final options = Map<String, Object?>.from(profile.options)
      ..remove(AsrLocalEngineOptions.optionLocalEngineToken);
    return profile.copyWith(
      baseUrl: hasRuntimeBase ? '' : profile.baseUrl,
      options: options,
    );
  }
}
