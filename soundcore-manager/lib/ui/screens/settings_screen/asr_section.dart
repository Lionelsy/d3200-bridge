part of '../settings_screen.dart';

const ButtonStyle _localModelActionStyle = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size(0, AppLayout.controlMd)),
  padding: WidgetStatePropertyAll(
    EdgeInsets.symmetric(horizontal: AppSpacing.xs),
  ),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

String _formatTranscriptionModelSize(int bytes) {
  const int mib = 1024 * 1024;
  const int gib = 1024 * mib;
  if (bytes >= gib) {
    return '${(bytes / gib).toStringAsFixed(2)} GiB';
  }
  return '${(bytes / mib).round()} MiB';
}

String _localModelErrorText(String? error, AppLocalizations l) {
  final info = describeTranscriptionModelError(error);
  if (info.kind == TranscriptionModelErrorKind.httpStatus &&
      info.httpStatus != null) {
    return l.settingsAsrLocalErrorHttpStatus(info.httpStatus!);
  }
  return switch (info.kind) {
    TranscriptionModelErrorKind.invalidModel =>
      l.settingsAsrLocalErrorInvalidModel,
    TranscriptionModelErrorKind.invalidSource =>
      l.settingsAsrLocalErrorInvalidSource,
    TranscriptionModelErrorKind.invalidMirrorUrl =>
      l.settingsAsrLocalErrorInvalidMirrorUrl,
    TranscriptionModelErrorKind.noSource => l.settingsAsrLocalErrorNoSource,
    TranscriptionModelErrorKind.diskCheckFailed =>
      l.settingsAsrLocalErrorDiskCheckFailed,
    TranscriptionModelErrorKind.insufficientDiskSpace =>
      l.settingsAsrLocalErrorInsufficientDiskSpace,
    TranscriptionModelErrorKind.networkFailed => l.settingsAsrLocalErrorNetwork,
    TranscriptionModelErrorKind.ioFailed => l.settingsAsrLocalErrorIo,
    TranscriptionModelErrorKind.contentLengthMismatch =>
      l.settingsAsrLocalErrorContentLength,
    TranscriptionModelErrorKind.sizeMismatch =>
      l.settingsAsrLocalErrorSizeMismatch,
    TranscriptionModelErrorKind.checksumMismatch =>
      l.settingsAsrLocalErrorChecksum,
    TranscriptionModelErrorKind.invalidFile =>
      l.settingsAsrLocalErrorInvalidFile,
    TranscriptionModelErrorKind.manifestWriteFailed =>
      l.settingsAsrLocalErrorManifest,
    TranscriptionModelErrorKind.proxyUnsupported =>
      l.settingsAsrLocalErrorProxy,
    TranscriptionModelErrorKind.deleteFailed => l.settingsAsrLocalErrorDelete,
    TranscriptionModelErrorKind.httpStatus ||
    TranscriptionModelErrorKind.generic => l.settingsAsrLocalErrorGeneric,
  };
}

String _primaryTranscriptionSourceLabel(TranscriptionModel model) {
  final repo = model.repo.trim();
  return repo.isEmpty ? model.id : repo;
}

String _localModelSourceTooltip(TranscriptionModel model) {
  final lines = <String>[];
  for (final source in model.sources) {
    final repo = source.repo.trim();
    final revision = source.revision.trim();
    final short = revision.length > 12 ? revision.substring(0, 12) : revision;
    final label = switch (source.kind) {
      TranscriptionModelSourceKind.huggingFace => 'Hugging Face',
      TranscriptionModelSourceKind.modelScope => 'ModelScope',
      TranscriptionModelSourceKind.customMirror => 'Mirror',
    };
    final detail = repo.isEmpty ? source.url : (short.isEmpty ? repo : '$repo@$short');
    lines.add('$label: $detail');
  }
  return lines.isEmpty ? model.id : lines.join('\n');
}

String _localDownloadSourceLabel(
  TranscriptionModelDownloadSource source,
  AppLocalizations l,
) {
  return switch (source) {
    TranscriptionModelDownloadSource.auto =>
      l.settingsAsrLocalDownloadSourceAuto,
    TranscriptionModelDownloadSource.modelScope =>
      l.settingsAsrLocalDownloadSourceModelScope,
    TranscriptionModelDownloadSource.huggingFace =>
      l.settingsAsrLocalDownloadSourceHuggingFace,
    TranscriptionModelDownloadSource.customMirror =>
      l.settingsAsrLocalDownloadSourceMirror,
  };
}

String _localModelChannelsText(
  TranscriptionModel model, {
  required TranscriptionModelDownloadSource downloadSource,
  required bool preferModelScope,
}) {
  final effectivePreference =
      downloadSource == TranscriptionModelDownloadSource.customMirror
      ? TranscriptionModelDownloadSource.auto
      : downloadSource;
  final ordered = model.sourcesFor(
    preference: effectivePreference,
    preferModelScope: preferModelScope,
  );
  final labels = <String>[];
  for (final source in ordered) {
    final label = switch (source.kind) {
      TranscriptionModelSourceKind.modelScope => 'ModelScope',
      TranscriptionModelSourceKind.huggingFace => 'Hugging Face',
      TranscriptionModelSourceKind.customMirror => 'Mirror',
    };
    if (!labels.contains(label)) labels.add(label);
  }
  return labels.join(' / ');
}

String? _localModelTierLabel(String tier, AppLocalizations l) {
  return switch (tier.trim().toLowerCase()) {
    'default' => l.settingsAsrLocalTierDefault,
    'flagship' => l.settingsAsrLocalTierFlagship,
    'multilingual' => l.settingsAsrLocalTierMultilingual,
    _ => null,
  };
}

({String? path, String? sha256}) _localModelPrimaryFile(
  TranscriptionModel model,
) {
  final files = model.files;
  if (files.isEmpty) return (path: null, sha256: null);
  // Catalog entries list the primary weight file first.
  final primary = files.first;
  return (path: primary.path, sha256: primary.sha256);
}

String _providerLabel(String providerId, AppLocalizations l) {
  return switch (providerId) {
    AsrProviderIds.openAi => l.settingsAsrProviderOpenAi,
    AsrProviderIds.inference => l.settingsAsrProviderInference,
    AsrProviderIds.doubaoStream => l.settingsAsrProviderDoubao,
    AsrProviderIds.xfyunIat => l.settingsAsrProviderXfyunIat,
    AsrProviderIds.xfyunLfasr => l.settingsAsrProviderXfyunLfasr,
    AsrProviderIds.xfyunRtasr => l.settingsAsrProviderXfyunRtasr,
    _ => providerId,
  };
}

String _catalogEntryLabel(AsrProviderCatalogEntry entry, AppLocalizations l) {
  return switch (entry.id) {
    'openai' => l.settingsAsrProviderOpenAi,
    'groq' => l.settingsAsrProviderGroq,
    'siliconflow' => l.settingsAsrProviderSiliconflow,
    'together' => l.settingsAsrProviderTogether,
    'mistral' => l.settingsAsrProviderMistral,
    'custom' => l.settingsAsrProviderCustom,
    'local' => l.presetLabelLocal,
    'dashscope' => l.settingsAsrProviderBailian,
    'doubao' => l.settingsAsrProviderDoubao,
    'xfyunIat' => l.settingsAsrProviderXfyunIat,
    'xfyunLfasr' => l.settingsAsrProviderXfyunLfasr,
    'xfyunRtasr' => l.settingsAsrProviderXfyunRtasr,
    _ => entry.label,
  };
}

enum _AsrModeChoice { off, local, cloud }

TranscriptionModel _defaultTranscriptionModel() =>
    TranscriptionModelCatalog.byId(TranscriptionModelCatalog.defaultModelId) ??
    TranscriptionModelCatalog.models.first;

/// Controller state observed by the ASR section.
///
/// Realtime recording ticks and live transcript drafts notify the controller
/// every ~150 ms; this slice keeps the ASR hub off that hot path and rebuilds
/// only when the auto-transcribe switch or a credential badge changes.
class _AsrControllerSnapshot {
  const _AsrControllerSnapshot({
    required this.enabled,
    required this.credentials,
  });

  final bool enabled;
  final Map<String, AsrProfileCredentialStatus> credentials;

  AsrProfileCredentialStatus statusFor(String profileId) =>
      credentials[profileId] ?? AsrProfileCredentialStatus.missing;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _AsrControllerSnapshot ||
        other.enabled != enabled ||
        other.credentials.length != credentials.length) {
      return false;
    }
    for (final entry in credentials.entries) {
      if (other.credentials[entry.key] != entry.value) return false;
    }
    return true;
  }

  @override
  int get hashCode => Object.hash(
    enabled,
    Object.hashAllUnordered(
      credentials.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );
}

/// 「语音转文字」：one explicit mode (off / local model / cloud or custom),
/// one compact panel per mode, and the auto-transcribe switch underneath.
///
/// Legacy `asr_settings.json` is migrated by the profile store when profiles
/// are loaded; this UI only reads and writes the unified profile document.
class _AsrSection extends StatefulWidget {
  const _AsrSection({this.modelStore, this.engineService});

  final TranscriptionModelStore? modelStore;
  final TranscriptionEngineService? engineService;

  @override
  State<_AsrSection> createState() => _AsrSectionState();
}

class _AsrSectionState extends State<_AsrSection> {
  final TextEditingController _localMirrorUrl = TextEditingController();
  final TextEditingController _localIdleSeconds = TextEditingController();
  final TextEditingController _localContext = TextEditingController();

  TranscriptionModelDownloadSource _localDownloadSource =
      TranscriptionModelDownloadSource.auto;
  String? _localOfflineModelId;
  String? _localMirrorError;
  String? _localIdleError;
  final Set<String> _localCancelBusy = <String>{};
  bool _releasingLocalEngine = false;
  int _hotwordEnabledCount = 0;

  List<AsrProfile> _profiles = <AsrProfile>[];
  String? _activeProfileId;
  bool _loaded = false;
  bool _saving = false;
  bool _rechecking = false;
  String? _testingProfileId;
  final Set<String> _deletingProfileIds = <String>{};
  bool _profilesUnsupported = false;
  bool _profilesCorrupt = false;
  bool _profilesBlocked = false;

  /// When the user picks the cloud mode while only unsupported legacy
  /// profiles exist (or none), the cloud panel stays visible even though no
  /// active profile can be selected. Cleared on any real selection/off.
  bool _pendingCloudMode = false;

  TranscriptionModelStore get _modelStore =>
      widget.modelStore ?? TranscriptionModelStore.instance;

  TranscriptionEngineService get _engineService =>
      widget.engineService ?? TranscriptionEngineService.instance;

  bool get _busy =>
      _saving ||
      _rechecking ||
      _testingProfileId != null ||
      _deletingProfileIds.isNotEmpty;

  bool _loadStarted = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadStarted || !Visibility.of(context)) return;
    _loadStarted = true;
    unawaited(_load());
    unawaited(_refreshModelStates());
  }

  Future<void> _refreshModelStates() async {
    try {
      await _modelStore.refresh();
    } catch (_) {
      // Cards keep their notDownloaded state until a later refresh succeeds.
    }
  }

  @override
  void dispose() {
    _localMirrorUrl.dispose();
    _localIdleSeconds.dispose();
    _localContext.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final controller = context.read<RecorderController>();
    AsrProfilesDocument doc;
    try {
      doc = await controller.loadAsrProfiles();
    } catch (_) {
      doc = AsrProfilesDocument.empty;
    }
    if (!mounted) return;
    final local = doc.profileById(AsrLocalEngineOptions.profileId);
    final idleSeconds = local == null
        ? AsrLocalEngineOptions.defaultIdleTimeoutSeconds
        : AsrLocalEngineProfile.idleTimeoutSecondsOf(local);
    final mirror =
        local?.optionString(AsrLocalEngineOptions.optionMirrorUrl)?.trim() ??
        '';
    final downloadSource = local == null
        ? TranscriptionModelDownloadSource.auto
        : AsrLocalEngineProfile.downloadSourceOf(local);
    final offlineModelId = local == null
        ? null
        : AsrLocalEngineProfile.offlineModelIdOf(local);
    final contextText =
        local?.optionString(AsrLocalEngineOptions.optionContext)?.trim() ?? '';
    final hotwords = await HotwordStore.ensureLoaded();
    if (!mounted) return;
    _localIdleSeconds.text = '$idleSeconds';
    _localMirrorUrl.text = mirror;
    _localContext.text = contextText;
    setState(() {
      _hotwordEnabledCount = hotwords.where((entry) => entry.enabled).length;
      _localDownloadSource = downloadSource;
      _localOfflineModelId = offlineModelId;
      _profiles = List<AsrProfile>.from(doc.profiles);
      _activeProfileId = doc.activeProfileId;
      _profilesUnsupported =
          doc.unsupportedSchema || controller.asrProfilesUnsupportedSchema;
      _profilesCorrupt = doc.corrupt || controller.asrProfilesCorrupt;
      _profilesBlocked = controller.asrProfilesBlocked;
      _pendingCloudMode = false;
      _localMirrorError = null;
      _localIdleError = null;
      _loaded = true;
    });
  }

  void _applyDocument(AsrProfilesDocument doc) {
    final controller = context.read<RecorderController>();
    _profiles = List<AsrProfile>.from(doc.profiles);
    _activeProfileId = doc.activeProfileId;
    _profilesUnsupported =
        doc.unsupportedSchema || controller.asrProfilesUnsupportedSchema;
    _profilesCorrupt = doc.corrupt || controller.asrProfilesCorrupt;
    _profilesBlocked = controller.asrProfilesBlocked;
    if (_activeProfileId != null) _pendingCloudMode = false;
  }

  void _refreshFromController() {
    final controller = context.read<RecorderController>();
    _profiles = List<AsrProfile>.from(controller.asrProfiles);
    _activeProfileId = controller.activeAsrProfileId;
    _profilesUnsupported = controller.asrProfilesUnsupportedSchema;
    _profilesCorrupt = controller.asrProfilesCorrupt;
    _profilesBlocked = controller.asrProfilesBlocked;
    if (_activeProfileId != null) _pendingCloudMode = false;
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  AsrProfile? get _activeProfile {
    final id = _activeProfileId;
    if (id == null) return null;
    for (final profile in _profiles) {
      if (profile.id == id) return profile;
    }
    return null;
  }

  bool _isLocalEngineProfile(AsrProfile profile) =>
      profile.id == AsrLocalEngineOptions.profileId ||
      AsrLocalEngineProfile.matches(profile);

  AsrProfile? get _localEngineProfile {
    for (final profile in _profiles) {
      if (profile.id == AsrLocalEngineOptions.profileId) return profile;
    }
    final active = _activeProfile;
    if (active != null && AsrLocalEngineProfile.matches(active)) return active;
    return null;
  }

  List<AsrProfile> get _cloudProfiles => _profiles
      .where((profile) => !_isLocalEngineProfile(profile))
      .toList(growable: false);

  _AsrModeChoice get _mode {
    final active = _activeProfile;
    if (active != null) {
      return _isLocalEngineProfile(active)
          ? _AsrModeChoice.local
          : _AsrModeChoice.cloud;
    }
    return _pendingCloudMode ? _AsrModeChoice.cloud : _AsrModeChoice.off;
  }

  String get _localModelId {
    final profile = _localEngineProfile;
    if (profile == null) return TranscriptionModelCatalog.defaultModelId;
    return AsrLocalEngineProfile.modelIdOf(profile);
  }

  bool get _localModelNeedsUpgrade {
    final profile = _localEngineProfile;
    if (profile == null) return false;
    return TranscriptionModelCatalog.byId(
          AsrLocalEngineProfile.modelIdOf(profile),
        ) ==
        null;
  }

  AsrProviderAdapter? _adapterFor(String providerId) =>
      AsrProviderRegistry.byId(providerId);

  bool _isProfileConfigured(String? id) {
    if (id == null) return false;
    AsrProfile? profile;
    for (final item in _profiles) {
      if (item.id == id) {
        profile = item;
        break;
      }
    }
    if (profile == null) return false;
    final raw = profile.baseUrl.trim();
    if (raw.isNotEmpty && normalizedAsrBaseUrl(raw) == null) return false;
    final adapter = _adapterFor(profile.provider);
    if (adapter == null) return false;
    if (adapter.capabilities.requiresBaseUrl && raw.isEmpty) return false;
    return true;
  }

  String? _validateLocalIdleTimeout(AppLocalizations l) {
    final value = int.tryParse(_localIdleSeconds.text.trim());
    if (value == null ||
        value < AsrLocalEngineOptions.minIdleTimeoutSeconds ||
        value > AsrLocalEngineOptions.maxIdleTimeoutSeconds) {
      return l.settingsAsrLocalIdleRangeError(
        AsrLocalEngineOptions.minIdleTimeoutSeconds,
        AsrLocalEngineOptions.maxIdleTimeoutSeconds,
        AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
      );
    }
    return null;
  }

  String? _validateLocalMirrorUrlValue(
    String rawInput,
    AppLocalizations l, {
    bool requiredWhenCustom = false,
  }) {
    final raw = rawInput.trim();
    if (raw.isEmpty) {
      return requiredWhenCustom
          ? l.settingsAsrLocalErrorInvalidMirrorUrl
          : null;
    }
    if (RegExp(r'\s').hasMatch(raw)) {
      return l.settingsAsrLocalErrorInvalidMirrorUrl;
    }
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasAuthority || uri.host.isEmpty) {
      return l.settingsAsrLocalErrorInvalidMirrorUrl;
    }
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') {
      return l.settingsAsrLocalErrorInvalidMirrorUrl;
    }
    if (uri.userInfo.isNotEmpty) {
      return l.settingsAsrLocalErrorInvalidMirrorUrl;
    }
    return null;
  }

  String? _validateLocalMirrorUrl(
    AppLocalizations l, {
    bool requiredWhenCustom = false,
  }) => _validateLocalMirrorUrlValue(
    _localMirrorUrl.text,
    l,
    requiredWhenCustom: requiredWhenCustom,
  );

  Future<bool> _persistLocalEngineProfile({
    String? modelId,
    String? offlineModelId,
    bool clearOfflineModelId = false,
    TranscriptionModelDownloadSource? downloadSource,
    String? mirrorUrlOverride,
    bool persistAdvancedDrafts = false,
    bool persistMirrorDraft = false,
    required bool activate,
    bool announce = true,
    String? customSnack,
  }) async {
    if (_busy) return false;
    final l = context.l10n;
    final existing = _localEngineProfile;
    final persistedSource = existing == null
        ? TranscriptionModelDownloadSource.auto
        : AsrLocalEngineProfile.downloadSourceOf(existing);
    final persistedMirror =
        existing?.optionString(AsrLocalEngineOptions.optionMirrorUrl)?.trim() ??
        '';
    final persistedIdleSeconds = existing == null
        ? AsrLocalEngineOptions.defaultIdleTimeoutSeconds
        : AsrLocalEngineProfile.idleTimeoutSecondsOf(existing);
    final persistedContext =
        existing?.optionString(AsrLocalEngineOptions.optionContext)?.trim() ??
        '';

    final updatingSource = downloadSource != null || persistMirrorDraft;
    final chosenSource = downloadSource ??
        (persistMirrorDraft ? _localDownloadSource : persistedSource);

    final idleError = persistAdvancedDrafts ? _validateLocalIdleTimeout(l) : null;
    final rawMirrorCandidate = mirrorUrlOverride?.trim() ??
        (persistMirrorDraft ? _localMirrorUrl.text.trim() : persistedMirror);
    String? mirrorError;
    if (persistMirrorDraft ||
        downloadSource == TranscriptionModelDownloadSource.customMirror) {
      mirrorError =
          chosenSource == TranscriptionModelDownloadSource.customMirror
          ? _validateLocalMirrorUrlValue(
              rawMirrorCandidate,
              l,
              requiredWhenCustom: true,
            )
          : (persistMirrorDraft
                ? _validateLocalMirrorUrlValue(
                    rawMirrorCandidate,
                    l,
                    requiredWhenCustom: false,
                  )
                : null);
    }
    if (idleError != null || mirrorError != null) {
      setState(() {
        if (persistAdvancedDrafts) _localIdleError = idleError;
        if (persistMirrorDraft || updatingSource) {
          _localMirrorError = mirrorError;
        }
      });
      _showSnack(l.asrSettingsUnsavedSnack(idleError ?? mirrorError!));
      return false;
    }

    final controller = context.read<RecorderController>();
    final chosenModelId = modelId ?? _localModelId;
    final rawOfflineId = clearOfflineModelId
        ? null
        : (offlineModelId ?? _localOfflineModelId);
    final chosenOfflineId =
        (rawOfflineId == null ||
            rawOfflineId.isEmpty ||
            rawOfflineId == chosenModelId)
        ? null
        : rawOfflineId;
    final idleSeconds = persistAdvancedDrafts
        ? int.parse(_localIdleSeconds.text.trim())
        : persistedIdleSeconds;
    final mirror = (persistMirrorDraft || mirrorUrlOverride != null)
        ? rawMirrorCandidate
        : persistedMirror;
    final contextText = persistAdvancedDrafts
        ? _localContext.text.trim()
        : persistedContext;
    final options = <String, Object?>{...?existing?.options};
    options.remove(AsrLocalEngineOptions.optionLocalEngineToken);
    options[AsrLocalEngineOptions.optionEngine] =
        AsrLocalEngineOptions.enginePcm2text;
    options[AsrLocalEngineOptions.optionModelId] = chosenModelId;
    options[AsrLocalEngineOptions.optionIdleTimeoutSeconds] = idleSeconds;
    if (chosenOfflineId == null) {
      options.remove(AsrLocalEngineOptions.optionOfflineModelId);
    } else {
      options[AsrLocalEngineOptions.optionOfflineModelId] = chosenOfflineId;
    }
    if (mirror.isEmpty) {
      options.remove(AsrLocalEngineOptions.optionMirrorUrl);
    } else {
      options[AsrLocalEngineOptions.optionMirrorUrl] = mirror;
    }
    if (chosenSource == TranscriptionModelDownloadSource.auto &&
        mirror.isEmpty) {
      options.remove(AsrLocalEngineOptions.optionDownloadSource);
    } else {
      options[AsrLocalEngineOptions.optionDownloadSource] =
          chosenSource.wireName;
    }
    if (contextText.isEmpty) {
      options.remove(AsrLocalEngineOptions.optionContext);
    } else {
      options[AsrLocalEngineOptions.optionContext] = contextText;
    }
    final profile = AsrProfile(
      id: AsrLocalEngineOptions.profileId,
      label: l.settingsAsrLocalProfileLabel,
      provider: AsrProviderIds.inference,
      baseUrl: '',
      model: '',
      language: existing?.language ?? '',
      mode: AsrMode.batch,
      chunkSeconds: existing == null
          ? 30
          : (existing.chunkSeconds < 30 ? 30 : existing.chunkSeconds),
      timeoutMs: existing?.timeoutMs ?? AsrSettings.defaultTimeoutMs,
      options: options,
      secretRef: null,
      verifiedAt: existing?.verifiedAt,
    );
    setState(() => _saving = true);
    late final AsrProfileSaveResult result;
    try {
      result = activate
          ? await controller.saveAsrProfileAndActivate(profile: profile)
          : await controller.saveAsrProfile(profile: profile);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return false;
    setState(() {
      _applyDocument(result.document);
      if (persistAdvancedDrafts) {
        _localIdleSeconds.text = '$idleSeconds';
        _localContext.text = contextText;
        _localIdleError = null;
      }
      if (persistMirrorDraft || mirrorUrlOverride != null) {
        _localMirrorUrl.text = mirror;
        _localMirrorError = null;
      }
      if (updatingSource) {
        _localDownloadSource = chosenSource;
        _localMirrorError = null;
      }
      _localOfflineModelId = chosenOfflineId;
    });
    if (!result.ok) {
      _showSnack(result.message);
      return false;
    }
    if (announce) {
      final model = TranscriptionModelCatalog.byId(chosenModelId);
      _showSnack(
        customSnack ??
            (activate
                ? l.settingsAsrLocalModelSelected(
                    model?.displayName ?? chosenModelId,
                  )
                : l.settingsAsrLocalSettingsSaved),
      );
    }
    return true;
  }

  Future<void> _saveLocalEngineSettings() async {
    await _persistLocalEngineProfile(
      persistAdvancedDrafts: true,
      activate: false,
    );
  }

  Future<bool> _saveLocalMirrorSettings({
    String? mirrorUrlOverride,
    TranscriptionModelDownloadSource? downloadSource,
    bool announce = true,
  }) async {
    return _persistLocalEngineProfile(
      downloadSource: downloadSource ?? _localDownloadSource,
      mirrorUrlOverride: mirrorUrlOverride,
      persistMirrorDraft: true,
      activate: _localEngineProfile == null,
      announce: announce,
    );
  }

  Future<bool> _selectDownloadSource(
    TranscriptionModelDownloadSource next,
  ) async {
    if (_busy) return false;
    final l = context.l10n;
    setState(() {
      _localDownloadSource = next;
      _localMirrorError = null;
    });
    if (next == TranscriptionModelDownloadSource.customMirror) {
      final mirrorError = _validateLocalMirrorUrl(
        l,
        requiredWhenCustom: true,
      );
      if (mirrorError != null) {
        return true;
      }
      return _persistLocalEngineProfile(
        downloadSource: next,
        persistMirrorDraft: true,
        activate: _localEngineProfile == null,
        customSnack: l.settingsAsrLocalDownloadSourceSaved(
          _localDownloadSourceLabel(next, l),
        ),
      );
    }
    return _persistLocalEngineProfile(
      downloadSource: next,
      activate: _localEngineProfile == null,
      customSnack: l.settingsAsrLocalDownloadSourceSaved(
        _localDownloadSourceLabel(next, l),
      ),
    );
  }

  Future<bool> _selectOfflineModel(String next) async {
    if (_busy) return false;
    final l = context.l10n;
    final clear = next.isEmpty || next == _localModelId;
    final model = clear ? null : TranscriptionModelCatalog.byId(next);
    final label = clear
        ? l.settingsAsrLocalOfflineModelFollow
        : (model?.displayName ?? next);
    return _persistLocalEngineProfile(
      offlineModelId: clear ? null : next,
      clearOfflineModelId: clear,
      activate: _localEngineProfile == null,
      customSnack: l.settingsAsrLocalOfflineModelSaved(label),
    );
  }

  Future<void> _downloadModel(
    TranscriptionModel model, {
    TranscriptionModelDownloadSource? downloadSourceOverride,
    String? mirrorUrlOverride,
  }) async {
    final l = context.l10n;
    final source = downloadSourceOverride ?? _localDownloadSource;
    String? mirror;
    if (source == TranscriptionModelDownloadSource.customMirror) {
      final rawMirror = (mirrorUrlOverride ?? _localMirrorUrl.text).trim();
      final mirrorError = _validateLocalMirrorUrlValue(
        rawMirror,
        l,
        requiredWhenCustom: true,
      );
      if (mirrorError != null) {
        if (mounted) {
          setState(() {
            _localMirrorError = mirrorError;
          });
          _showSnack(mirrorError);
        }
        return;
      }
      mirror = rawMirror;
      final existing = _localEngineProfile;
      final persistedSource = existing == null
          ? TranscriptionModelDownloadSource.auto
          : AsrLocalEngineProfile.downloadSourceOf(existing);
      final persistedMirror =
          existing?.optionString(AsrLocalEngineOptions.optionMirrorUrl)?.trim() ??
          '';
      if (existing == null ||
          persistedSource != TranscriptionModelDownloadSource.customMirror ||
          persistedMirror != rawMirror) {
        final saved = await _saveLocalMirrorSettings(
          mirrorUrlOverride: rawMirror,
          downloadSource: TranscriptionModelDownloadSource.customMirror,
          announce: false,
        );
        if (!mounted || !saved) return;
      }
    }
    try {
      await _modelStore.download(
        model,
        mirrorUrl: mirror,
        downloadSource: source,
        preferModelScope: AppL10n.isZh,
      );
    } catch (_) {
      if (mounted) {
        _showSnack(l.settingsAsrLocalErrorGeneric);
      }
    }
  }

  Future<void> _downloadRecommendedModel() async {
    if (_busy) return;
    final defaultModel = _defaultTranscriptionModel();
    if (_localEngineProfile == null || _localModelId != defaultModel.id) {
      final ok = await _persistLocalEngineProfile(
        modelId: defaultModel.id,
        activate: true,
        announce: false,
      );
      if (!ok) return;
    }
    await _downloadModel(defaultModel);
  }

  Future<void> _switchToDefaultModel() async {
    final defaultModel = _defaultTranscriptionModel();
    await _persistLocalEngineProfile(
      modelId: defaultModel.id,
      activate: true,
    );
  }

  Future<void> _cancelModel(TranscriptionModel model) async {
    if (_localCancelBusy.contains(model.id)) return;
    setState(() => _localCancelBusy.add(model.id));
    try {
      await _modelStore.cancel(model.id);
    } catch (_) {
      if (mounted) {
        _showSnack(context.l10n.settingsAsrLocalErrorGeneric);
      }
    } finally {
      if (mounted) setState(() => _localCancelBusy.remove(model.id));
    }
  }

  Future<void> _confirmDeleteModel(
    TranscriptionModel model,
    AppLocalizations l,
  ) async {
    if (_deletingProfileIds.contains('model:${model.id}')) return;
    final inUse = _localModelId == model.id || _localOfflineModelId == model.id;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('settings-asr-local-delete-dialog'),
        title: Text(l.settingsAsrLocalDeleteTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l.settingsAsrLocalDeleteBody(
                model.displayName,
                _formatTranscriptionModelSize(model.bytes),
              ),
            ),
            if (inUse) ...[
              const SizedBox(height: AppSpacing.sm),
              Text(
                l.settingsAsrLocalDeleteInUseWarning(model.displayName),
                key: const ValueKey(
                  'settings-asr-local-delete-in-use-warning',
                ),
                style: TextStyle(
                  color: context.appColors.warning,
                  fontSize: 12,
                  height: 1.3,
                ),
              ),
            ],
          ],
        ),
        actions: <Widget>[
          TextButton(
            key: const ValueKey('settings-asr-local-delete-cancel'),
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            key: const ValueKey('settings-asr-local-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l.settingsAsrDeleteConfirmAction),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final snapshot = _modelStore.stateFor(model.id);
    if (snapshot.status == TranscriptionModelStatus.downloading ||
        snapshot.status == TranscriptionModelStatus.verifying) {
      _showSnack(l.settingsAsrLocalErrorDelete);
      return;
    }
    setState(() => _deletingProfileIds.add('model:${model.id}'));
    if (inUse) {
      try {
        await _engineService.releaseNow();
      } catch (_) {
        // Stopping the helper is best effort; deletion proceeds fail-closed.
      }
    }
    try {
      await _modelStore.deleteModel(model.id);
    } catch (_) {
      if (mounted) _showSnack(l.settingsAsrLocalErrorDelete);
      return;
    } finally {
      if (mounted) setState(() => _deletingProfileIds.remove('model:${model.id}'));
    }
    if (!mounted) return;
    final after = _modelStore.stateFor(model.id);
    if (after.status == TranscriptionModelStatus.failed &&
        after.error == TranscriptionModelErrors.deleteFailed) {
      _showSnack(l.settingsAsrLocalErrorDelete);
      return;
    }
    if (_localOfflineModelId == model.id && _localEngineProfile != null) {
      await _persistLocalEngineProfile(
        clearOfflineModelId: true,
        activate: false,
        announce: false,
      );
    }
    if (!mounted) return;
    _showSnack(l.settingsAsrLocalDeleted(model.displayName));
  }

  Future<void> _releaseLocalEngine(AppLocalizations l) async {
    if (_releasingLocalEngine) return;
    setState(() => _releasingLocalEngine = true);
    try {
      await _engineService.releaseNow();
    } catch (_) {
      // Releasing is best effort; the health row still shows the state.
    } finally {
      if (mounted) setState(() => _releasingLocalEngine = false);
    }
    if (!mounted) return;
    _showSnack(l.settingsAsrLocalReleaseDone);
  }

  int _localModelPercent(
    TranscriptionModel model,
    TranscriptionModelState state,
  ) {
    final total = state.totalBytes > 0 ? state.totalBytes : model.bytes;
    if (total <= 0) return 0;
    final downloaded = state.downloadedBytes.clamp(0, total);
    return (downloaded * 100) ~/ total;
  }

  String _localStatusLabel(
    TranscriptionModel model,
    TranscriptionModelState state,
    AppLocalizations l,
  ) {
    switch (state.status) {
      case TranscriptionModelStatus.notDownloaded:
        return l.settingsAsrStatusNotDownloaded;
      case TranscriptionModelStatus.downloading:
        return l.settingsAsrLocalStatusDownloading(
          _localModelPercent(model, state),
        );
      case TranscriptionModelStatus.verifying:
        return l.settingsAsrLocalStatusVerifying;
      case TranscriptionModelStatus.ready:
        return l.settingsAsrLocalStatusReady;
      case TranscriptionModelStatus.failed:
        return l.settingsAsrLocalStatusFailed;
    }
  }

  // ── Mode / profile actions ─────────────────────────────────────────

  Future<bool> _selectAsrProfile(String? profileId) async {
    if (_busy) return false;
    final controller = context.read<RecorderController>();
    final ok = await controller.setActiveAsrProfile(profileId);
    if (!mounted) return false;
    if (!ok) {
      _showSnack(context.l10n.settingsAsrProfileNotFound);
      return false;
    }
    final updated = List<AsrProfile>.from(controller.asrProfiles);
    setState(() {
      _activeProfileId = profileId;
      if (updated.isNotEmpty || profileId == null) {
        _profiles = updated;
      }
      _profilesBlocked = controller.asrProfilesBlocked;
      _pendingCloudMode = false;
    });
    return true;
  }

  Future<void> _selectMode(_AsrModeChoice next) async {
    if (_busy) return;
    final current = _mode;
    if (current == next) return;
    switch (next) {
      case _AsrModeChoice.off:
        await _selectAsrProfile(null);
      case _AsrModeChoice.local:
        final local = _localEngineProfile;
        if (local == null) {
          await _persistLocalEngineProfile(
            modelId: TranscriptionModelCatalog.defaultModelId,
            activate: true,
          );
        } else if (_activeProfileId != local.id) {
          await _selectAsrProfile(local.id);
        }
      case _AsrModeChoice.cloud:
        final cloud = _cloudProfiles;
        if (cloud.isEmpty) {
          await _openProfileDialog();
          return;
        }
        final selectable = cloud
            .where((profile) => _adapterFor(profile.provider) != null)
            .toList();
        if (selectable.isEmpty) {
          setState(() => _pendingCloudMode = true);
          return;
        }
        await _selectAsrProfile(selectable.first.id);
    }
  }

  Future<void> _deleteProfile(AsrProfile profile) async {
    if (_busy) return;
    final l = context.l10n;
    final wasCloud = _mode == _AsrModeChoice.cloud;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey('settings-asr-delete-dialog'),
        title: Text(l.settingsAsrDeleteTitle),
        content: Text(l.settingsAsrDeleteBody(profile.label)),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(l.commonCancel),
          ),
          FilledButton(
            key: const ValueKey('settings-asr-delete-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(l.settingsAsrDeleteConfirmAction),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final controller = context.read<RecorderController>();
    setState(() => _deletingProfileIds.add(profile.id));
    late final AsrProfileSaveResult result;
    try {
      result = await controller.deleteAsrProfile(profile.id);
    } finally {
      if (mounted) setState(() => _deletingProfileIds.remove(profile.id));
    }
    if (!mounted) return;
    setState(() {
      _applyDocument(result.document);
      if (wasCloud && _activeProfileId == null) {
        _pendingCloudMode = _cloudProfiles.isNotEmpty;
      }
    });
    _showSnack(
      result.ok
          ? l.settingsAsrProfileDeleted
          : l.settingsAsrProfileDeleteFailed(result.message),
    );
  }

  Future<void> _testProfileRow(AsrProfile profile) async {
    if (_busy || _profilesBlocked) return;
    final controller = context.read<RecorderController>();
    setState(() => _testingProfileId = profile.id);
    late final AsrTranscriptionTestResult result;
    try {
      result = await controller.testAsrProfile(profile, savedProfile: true);
    } finally {
      if (mounted) setState(() => _testingProfileId = null);
    }
    if (!mounted) return;
    setState(() => _refreshFromController());
    _showSnack(
      result.isSuccess
          ? context.l10n.settingsAsrProfileTestSuccess
          : result.message,
    );
  }

  Future<void> _retryBlockedTransaction() async {
    if (_busy) return;
    final controller = context.read<RecorderController>();
    setState(() => _saving = true);
    late final AsrProfileSaveResult result;
    try {
      result = await controller.retryPendingAsrProfileTransaction();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() => _applyDocument(result.document));
    _showSnack(result.message);
  }

  Future<void> _discardBlockedTransaction() async {
    if (_busy) return;
    final controller = context.read<RecorderController>();
    setState(() => _saving = true);
    late final AsrProfileSaveResult result;
    try {
      result = await controller.discardPendingAsrProfileTransaction();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() => _applyDocument(result.document));
    _showSnack(result.message);
  }

  Future<void> _openProfileDialog({AsrProfile? profile}) async {
    if (_busy) return;
    final controller = context.read<RecorderController>();
    final entry = transcriptionProviderCatalog.first;
    final draftId = profile?.id ?? controller.generateAsrProfileId();
    final result = await showDialog<AsrProfileSaveResult>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => _AsrProfileEditorDialog(
        initialProfile: profile,
        initialEntry: profile == null ? entry : null,
        draftId: draftId,
        hasStoredSecret: profile?.secretRef != null,
        onTest: (candidate, {
          secretFields,
          required savedProfile,
          required stillCurrent,
        }) async {
          controller.asrTestResponseGuard = stillCurrent;
          try {
            return await controller.testAsrProfile(
              candidate,
              secretFields: secretFields,
              savedProfile: savedProfile,
            );
          } finally {
            // Clear only this request's guard; a later request may own the slot now.
            if (identical(controller.asrTestResponseGuard, stillCurrent)) {
              controller.asrTestResponseGuard = null;
            }
          }
        },
        onSave: (
          candidate, {
          secretFields,
          required clearSecret,
          required activate,
        }) {
          return activate
              ? controller.saveAsrProfileAndActivate(
                  profile: candidate,
                  secretFields: secretFields,
                  clearSecret: clearSecret,
                )
              : controller.saveAsrProfile(
                  profile: candidate,
                  secretFields: secretFields,
                  clearSecret: clearSecret,
                );
        },
      ),
    );
    if (!mounted) return;
    setState(() {
      if (result != null) {
        _applyDocument(result.document);
      } else {
        _refreshFromController();
      }
    });
    if (result != null) _showSnack(result.message);
  }

  Future<void> _recheckAsrService() async {
    if (_busy) return;
    setState(() => _rechecking = true);
    try {
      await context.read<RecorderController>().probeAsrEnvironment();
    } finally {
      if (mounted) setState(() => _rechecking = false);
    }
  }

  // ── Auto-transcribe availability ───────────────────────────────────

  ({bool available, bool canRetryToggle, bool canRecheck, String? reason})
  _autoAvailability(
    _AsrControllerSnapshot c,
    AppLocalizations l,
    AsrServiceHealth health,
    String? detail,
  ) {
    if (_profilesBlocked) {
      return (
        available: false,
        canRetryToggle: false,
        canRecheck: false,
        reason: l.settingsAsrProfileBlocked,
      );
    }
    final mode = _mode;
    if (mode == _AsrModeChoice.off) {
      return (
        available: false,
        canRetryToggle: false,
        canRecheck: false,
        reason: null,
      );
    }
    final documentHealthy = !_profilesCorrupt && !_profilesUnsupported;
    if (mode == _AsrModeChoice.local) {
      final profile = _localEngineProfile;
      if (profile == null) {
        return (
          available: false,
          canRetryToggle: false,
          canRecheck: false,
          reason: l.settingsAsrAutoNoLocalModel,
        );
      }
      final model = TranscriptionModelCatalog.byId(_localModelId);
      if (model == null) {
        return (
          available: false,
          canRetryToggle: false,
          canRecheck: false,
          reason: l.settingsAsrLocalModelUpgraded,
        );
      }
      final state = _modelStore.stateOf(model);
      if (state.status != TranscriptionModelStatus.ready) {
        return (
          available: false,
          canRetryToggle: false,
          canRecheck: false,
          reason: l.settingsAsrAutoNoLocalModel,
        );
      }
      if (health != AsrServiceHealth.ready &&
          health != AsrServiceHealth.stopped) {
        final failed = health == AsrServiceHealth.failed;
        final probeRecoverable =
            documentHealthy &&
            (failed || health == AsrServiceHealth.unavailable);
        return (
          available: false,
          canRetryToggle: documentHealthy && failed,
          canRecheck: probeRecoverable,
          reason: detail ??
              _asrHealthSubtitle(health, detail, configured: true, l: l),
        );
      }
      return (
        available: true,
        canRetryToggle: false,
        canRecheck: false,
        reason: null,
      );
    }
    final active = _activeProfile;
    if (active == null) {
      return (
        available: false,
        canRetryToggle: false,
        canRecheck: false,
        reason: l.settingsAsrNoProfiles,
      );
    }
    if (_adapterFor(active.provider) == null) {
      return (
        available: false,
        canRetryToggle: false,
        canRecheck: false,
        reason: l.settingsAsrUnsupportedProfile,
      );
    }
    if (c.statusFor(active.id) != AsrProfileCredentialStatus.complete) {
      return (
        available: false,
        canRetryToggle: false,
        canRecheck: false,
        reason: l.settingsAsrAutoCredentialMissing,
      );
    }
    if (!_isProfileConfigured(active.id)) {
      return (
        available: false,
        canRetryToggle: false,
        canRecheck: false,
        reason: detail ?? l.asrSettingsSubtitleUnavailable,
      );
    }
    if (health != AsrServiceHealth.ready &&
        health != AsrServiceHealth.stopped) {
      final failed = health == AsrServiceHealth.failed;
      final probeRecoverable =
          documentHealthy && (failed || health == AsrServiceHealth.unavailable);
      return (
        available: false,
        canRetryToggle: documentHealthy && failed,
        canRecheck: probeRecoverable,
        reason: detail ??
            _asrHealthSubtitle(health, detail, configured: true, l: l),
      );
    }
    return (
      available: true,
      canRetryToggle: false,
      canRecheck: false,
      reason: null,
    );
  }

  // ── Widgets ────────────────────────────────────────────────────────

  Widget _buildStatusBanners(AppLocalizations l) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_profilesUnsupported)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Text(
              l.settingsAsrProfileUnsupportedSchema,
              key: const ValueKey('settings-asr-profiles-unsupported'),
              style: TextStyle(
                color: context.appColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
        if (_profilesCorrupt)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Text(
              l.settingsAsrProfileCorrupt,
              key: const ValueKey('settings-asr-profiles-corrupt'),
              style: TextStyle(
                color: context.appColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
        if (_profilesBlocked)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l.settingsAsrProfileBlocked,
                  key: const ValueKey('settings-asr-profiles-blocked'),
                  style: TextStyle(
                    color: context.appColors.warning,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
                Wrap(
                  spacing: AppSpacing.xs,
                  runSpacing: AppSpacing.xs,
                  children: [
                    OutlinedButton(
                      key: const ValueKey('settings-asr-profiles-blocked-retry'),
                      onPressed: _busy ? null : _retryBlockedTransaction,
                      child: Text(l.settingsAsrProfileBlockedRetry),
                    ),
                    TextButton(
                      key: const ValueKey(
                        'settings-asr-profiles-blocked-discard',
                      ),
                      style: _rowActionStyle,
                      onPressed: _busy ? null : _discardBlockedTransaction,
                      child: Text(l.settingsAsrProfileBlockedDiscard),
                    ),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildLocalAdvanced(AppLocalizations l) {
    final selectedModel = TranscriptionModelCatalog.byId(_localModelId);
    final supportsContext = selectedModel?.supportsContext ?? false;
    return ExpansionTile(
      key: const ValueKey('settings-asr-local-advanced-toggle'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(top: AppSpacing.xs),
      minTileHeight: 36,
      maintainState: true,
      title: Text(
        l.settingsAsrAdvancedOptions,
        style: TextStyle(
          color: context.appColors.textSecondary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          height: 1.3,
        ),
      ),
      children: [
        Column(
          key: const ValueKey('settings-asr-local-settings'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: 140,
                child: _AsrField(
                  key: const ValueKey('settings-asr-local-idle-seconds'),
                  controller: _localIdleSeconds,
                  label: l.settingsAsrLocalIdleLabel,
                  hint: l.asrSettingsDefaultHint(
                    AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
                  ),
                  keyboardType: TextInputType.number,
                  errorText: _localIdleError,
                  onChanged: (_) {
                    setState(() {
                      if (_localIdleError != null) _localIdleError = null;
                    });
                  },
                ),
              ),
            ),
            if (supportsContext) ...[
              const SizedBox(height: AppSpacing.sm),
              _AsrField(
                key: const ValueKey('settings-asr-local-context'),
                controller: _localContext,
                label: l.settingsAsrLocalContextLabel,
                hint: l.settingsAsrLocalContextHint,
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: AppSpacing.xxs),
              Text(
                l.settingsAsrLocalContextHelp,
                key: const ValueKey('settings-asr-local-context-help'),
                style: TextStyle(
                  color: context.appColors.textMuted,
                  fontSize: 11,
                  height: 1.3,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.xs),
            Align(
              alignment: Alignment.centerRight,
              child: OutlinedButton(
                key: const ValueKey('settings-asr-local-save-settings'),
                style: const ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(
                    Size(0, AppLayout.controlMd),
                  ),
                ),
                onPressed: _busy ? null : _saveLocalEngineSettings,
                child: Text(l.settingsAsrLocalSaveSettings),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildLocalPanel(
    AppLocalizations l,
    TranscriptionModelState defaultState,
    List<TranscriptionModel> readyModels,
  ) {
    final defaultModel = _defaultTranscriptionModel();
    final selectedModel = TranscriptionModelCatalog.byId(_localModelId);
    final selectedState = selectedModel == null
        ? null
        : _modelStore.stateOf(selectedModel);
    final selectedReady =
        selectedState?.status == TranscriptionModelStatus.ready;
    final selectedTransferring =
        selectedState?.status == TranscriptionModelStatus.downloading ||
        selectedState?.status == TranscriptionModelStatus.verifying;
    final selectedCancelling =
        selectedModel != null && _localCancelBusy.contains(selectedModel.id);
    final missingSelectedCustomModel =
        selectedModel != null &&
        !selectedReady &&
        selectedModel.id != defaultModel.id;
    final defaultReady = defaultState.status == TranscriptionModelStatus.ready;
    final defaultTransferring =
        defaultState.status == TranscriptionModelStatus.downloading ||
        defaultState.status == TranscriptionModelStatus.verifying;
    final defaultCancelling = _localCancelBusy.contains(defaultModel.id);
    final readyIds = readyModels.map((model) => model.id).toSet();
    final offlineMissing =
        _localOfflineModelId != null &&
        _localOfflineModelId != _localModelId &&
        !readyIds.contains(_localOfflineModelId);
    final missingOfflineModel = offlineMissing
        ? TranscriptionModelCatalog.byId(_localOfflineModelId!)
        : null;
    final missingOfflineState = missingOfflineModel == null
        ? null
        : _modelStore.stateOf(missingOfflineModel);
    final missingOfflineTransferring =
        missingOfflineState?.status == TranscriptionModelStatus.downloading ||
        missingOfflineState?.status == TranscriptionModelStatus.verifying;
    final missingOfflineName =
        missingOfflineModel?.displayName ?? _localOfflineModelId ?? '';

    return Column(
      key: const ValueKey('settings-asr-local-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_localModelNeedsUpgrade) ...[
          Text(
            l.settingsAsrLocalModelUpgraded,
            key: const ValueKey('settings-asr-local-model-upgraded'),
            style: TextStyle(
              color: context.appColors.warning,
              fontSize: 12,
              height: 1.3,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
        ],
        if (selectedReady)
          Row(
            children: [
              Expanded(
                child: InputDecorator(
                  decoration: InputDecoration(
                    isDense: true,
                    labelText: l.settingsAsrLocalCurrentBadge,
                    border: const OutlineInputBorder(
                      borderRadius: AppRadius.controlBorder,
                    ),
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                      vertical: AppSpacing.xs,
                    ),
                  ),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      key: const ValueKey('settings-asr-local-model-selector'),
                      value: readyIds.contains(selectedModel!.id)
                          ? selectedModel.id
                          : null,
                      isExpanded: true,
                      isDense: true,
                      items: [
                        for (final model in readyModels)
                          DropdownMenuItem<String>(
                            value: model.id,
                            child: Text(
                              model.displayName,
                              key: ValueKey(
                                'settings-asr-local-current-model-name',
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: _busy
                          ? null
                          : (next) {
                              if (next == null || next == selectedModel.id) {
                                return;
                              }
                              unawaited(
                                _persistLocalEngineProfile(
                                  modelId: next,
                                  activate: true,
                                ),
                              );
                            },
                    ),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Text(
                l.settingsAsrLocalStatusReady,
                key: const ValueKey('settings-asr-local-ready-status'),
                style: TextStyle(
                  color: context.appColors.success,
                  fontSize: 12,
                  height: 1.3,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          )
        else ...[
          if (readyModels.isNotEmpty) ...[
            Row(
              children: [
                Expanded(
                  child: InputDecorator(
                    decoration: InputDecoration(
                      isDense: true,
                      labelText: l.settingsAsrLocalCurrentBadge,
                      border: const OutlineInputBorder(
                        borderRadius: AppRadius.controlBorder,
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.sm,
                        vertical: AppSpacing.xs,
                      ),
                    ),
                    child: DropdownButtonHideUnderline(
                      child: DropdownButton<String>(
                        key: const ValueKey(
                          'settings-asr-local-model-selector',
                        ),
                        value: null,
                        hint: Text(
                          l.settingsAsrLocalSelectModelHint,
                          overflow: TextOverflow.ellipsis,
                        ),
                        isExpanded: true,
                        isDense: true,
                        items: [
                          for (final model in readyModels)
                            DropdownMenuItem<String>(
                              value: model.id,
                              child: Text(
                                model.displayName,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                        ],
                        onChanged: _busy
                            ? null
                            : (next) {
                                if (next == null) return;
                                unawaited(
                                  _persistLocalEngineProfile(
                                    modelId: next,
                                    activate: true,
                                  ),
                                );
                              },
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                if (selectedModel != null && selectedState != null)
                  Flexible(
                    child: Text(
                      _localStatusLabel(selectedModel, selectedState, l),
                      key: const ValueKey('settings-asr-local-ready-status'),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                      textAlign: TextAlign.end,
                      style: TextStyle(
                        color: context.appColors.textSecondary,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
          if (missingSelectedCustomModel) ...[
            Text(
              l.settingsAsrLocalActiveModelMissing(selectedModel.displayName),
              key: const ValueKey('settings-asr-local-active-missing'),
              style: TextStyle(
                color: context.appColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            if (selectedTransferring && selectedState != null) ...[
              Text(
                _localStatusLabel(selectedModel, selectedState, l),
                key: ValueKey('settings-asr-local-status-${selectedModel.id}'),
                style: TextStyle(
                  color: context.appColors.textSecondary,
                  fontSize: 12,
                  height: 1.3,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: AppSpacing.xxs),
              Semantics(
                label: _localStatusLabel(selectedModel, selectedState, l),
                child: LinearProgressIndicator(
                  key: ValueKey(
                    'settings-asr-local-progress-${selectedModel.id}',
                  ),
                  value: selectedState.totalBytes > 0
                      ? (selectedState.downloadedBytes /
                                selectedState.totalBytes)
                            .clamp(0.0, 1.0)
                            .toDouble()
                      : null,
                  minHeight: 4,
                ),
              ),
              const SizedBox(height: AppSpacing.xxs),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  key: ValueKey('settings-asr-local-cancel-${selectedModel.id}'),
                  style: _localModelActionStyle,
                  onPressed: selectedCancelling
                      ? null
                      : () => _cancelModel(selectedModel),
                  child: Text(l.commonCancel),
                ),
              ),
            ] else ...[
              Wrap(
                spacing: AppSpacing.xs,
                runSpacing: AppSpacing.xs,
                children: [
                  FilledButton.icon(
                    key: ValueKey(
                      'settings-asr-local-download-active-${selectedModel.id}',
                    ),
                    onPressed: _busy ? null : () => _downloadModel(selectedModel),
                    icon: const Icon(Icons.download, size: 16),
                    label: Text(
                      l.settingsAsrLocalDownloadModelAction(
                        selectedModel.displayName,
                        _formatTranscriptionModelSize(selectedModel.bytes),
                      ),
                    ),
                  ),
                  if (defaultReady)
                    OutlinedButton.icon(
                      key: const ValueKey('settings-asr-local-switch-default'),
                      onPressed: _busy ? null : _switchToDefaultModel,
                      icon: const Icon(Icons.recommend_outlined, size: 16),
                      label: Text(l.settingsAsrLocalSwitchDefault),
                    ),
                ],
              ),
              if (selectedState?.status == TranscriptionModelStatus.failed) ...[
                const SizedBox(height: AppSpacing.xxs),
                Text(
                  _localModelErrorText(selectedState!.error, l),
                  key: ValueKey('settings-asr-local-error-${selectedModel.id}'),
                  style: TextStyle(
                    color: context.appColors.danger,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],
            ],
          ] else if (defaultReady)
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                key: const ValueKey('settings-asr-local-switch-default'),
                onPressed: _busy ? null : _switchToDefaultModel,
                icon: const Icon(Icons.recommend_outlined, size: 16),
                label: Text(l.settingsAsrLocalSwitchDefault),
              ),
            )
          else if (defaultTransferring) ...[
            Text(
              _localStatusLabel(defaultModel, defaultState, l),
              key: ValueKey('settings-asr-local-status-${defaultModel.id}'),
              style: TextStyle(
                color: context.appColors.textSecondary,
                fontSize: 12,
                height: 1.3,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: AppSpacing.xxs),
            Semantics(
              label: _localStatusLabel(defaultModel, defaultState, l),
              child: LinearProgressIndicator(
                key: ValueKey('settings-asr-local-progress-${defaultModel.id}'),
                value: defaultState.totalBytes > 0
                    ? (defaultState.downloadedBytes / defaultState.totalBytes)
                          .clamp(0.0, 1.0)
                          .toDouble()
                    : null,
                minHeight: 4,
              ),
            ),
            const SizedBox(height: AppSpacing.xxs),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                key: ValueKey('settings-asr-local-cancel-${defaultModel.id}'),
                style: _localModelActionStyle,
                onPressed: defaultCancelling
                    ? null
                    : () => _cancelModel(defaultModel),
                child: Text(l.commonCancel),
              ),
            ),
          ] else ...[
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                key: const ValueKey('settings-asr-local-download-recommended'),
                onPressed: _busy ? null : _downloadRecommendedModel,
                icon: const Icon(Icons.download, size: 16),
                label: Text(
                  l.settingsAsrLocalDownloadRecommended(
                    defaultModel.displayName,
                    _formatTranscriptionModelSize(defaultModel.bytes),
                  ),
                ),
              ),
            ),
            if (defaultState.status == TranscriptionModelStatus.failed) ...[
              const SizedBox(height: AppSpacing.xxs),
              Text(
                _localModelErrorText(defaultState.error, l),
                key: ValueKey('settings-asr-local-error-${defaultModel.id}'),
                style: TextStyle(
                  color: context.appColors.danger,
                  fontSize: 12,
                  height: 1.3,
                ),
              ),
            ],
          ],
        ],
        if (readyModels.isNotEmpty || offlineMissing) ...[
          const SizedBox(height: AppSpacing.sm),
          InputDecorator(
            decoration: InputDecoration(
              isDense: true,
              labelText: l.settingsAsrLocalOfflineModelLabel,
              border: const OutlineInputBorder(
                borderRadius: AppRadius.controlBorder,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.sm,
                vertical: AppSpacing.xs,
              ),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                key: const ValueKey('settings-asr-local-offline-model-selector'),
                value:
                    (_localOfflineModelId != null &&
                        _localOfflineModelId != _localModelId)
                    ? _localOfflineModelId!
                    : '',
                isExpanded: true,
                isDense: true,
                items: [
                  DropdownMenuItem<String>(
                    value: '',
                    child: Text(
                      l.settingsAsrLocalOfflineModelFollow,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (offlineMissing)
                    DropdownMenuItem<String>(
                      value: _localOfflineModelId!,
                      child: Text(
                        l.settingsAsrLocalOfflineModelMissingOption(
                          missingOfflineName,
                        ),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: context.appColors.warning),
                      ),
                    ),
                  for (final model in readyModels)
                    DropdownMenuItem<String>(
                      value: model.id,
                      child: Text(
                        model.displayName,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (next) {
                        if (next == null) return;
                        if (offlineMissing && next == _localOfflineModelId) {
                          return;
                        }
                        unawaited(_selectOfflineModel(next));
                      },
              ),
            ),
          ),
          if (offlineMissing) ...[
            const SizedBox(height: AppSpacing.xxs),
            Text(
              l.settingsAsrLocalOfflineModelMissingNotice(missingOfflineName),
              key: const ValueKey('settings-asr-local-offline-missing-notice'),
              style: TextStyle(
                color: context.appColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Wrap(
              spacing: AppSpacing.xs,
              runSpacing: AppSpacing.xs,
              children: [
                OutlinedButton(
                  key: const ValueKey('settings-asr-local-offline-reset'),
                  style: const ButtonStyle(
                    minimumSize: WidgetStatePropertyAll(
                      Size(0, AppLayout.controlMd),
                    ),
                  ),
                  onPressed: _busy ? null : () => _selectOfflineModel(''),
                  child: Text(l.settingsAsrLocalOfflineModelResetFollow),
                ),
                if (missingOfflineModel != null && !missingOfflineTransferring)
                  FilledButton.icon(
                    key: ValueKey(
                      'settings-asr-local-offline-download-${missingOfflineModel.id}',
                    ),
                    onPressed: _busy
                        ? null
                        : () => _downloadModel(missingOfflineModel),
                    icon: const Icon(Icons.download, size: 16),
                    label: Text(
                      l.settingsAsrLocalDownloadModelAction(
                        missingOfflineModel.displayName,
                        _formatTranscriptionModelSize(missingOfflineModel.bytes),
                      ),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.settingsAsrLocalOfflineModelHelp,
            key: const ValueKey('settings-asr-local-offline-model-help'),
            style: TextStyle(
              color: context.appColors.textMuted,
              fontSize: 11,
              height: 1.3,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        InputDecorator(
          decoration: InputDecoration(
            isDense: true,
            labelText: l.settingsAsrLocalDownloadSourceLabel,
            border: const OutlineInputBorder(
              borderRadius: AppRadius.controlBorder,
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.sm,
              vertical: AppSpacing.xs,
            ),
          ),
          child: DropdownButtonHideUnderline(
            child: DropdownButton<TranscriptionModelDownloadSource>(
              key: const ValueKey('settings-asr-local-download-source'),
              value: _localDownloadSource,
              isExpanded: true,
              isDense: true,
              items: [
                for (final source in TranscriptionModelDownloadSource.values)
                  DropdownMenuItem<TranscriptionModelDownloadSource>(
                    value: source,
                    child: Text(
                      _localDownloadSourceLabel(source, l),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: _busy
                  ? null
                  : (next) {
                      if (next == null || next == _localDownloadSource) return;
                      unawaited(_selectDownloadSource(next));
                    },
            ),
          ),
        ),
        if (_localDownloadSource == TranscriptionModelDownloadSource.auto) ...[
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.settingsAsrLocalDownloadSourceAutoHint,
            key: const ValueKey('settings-asr-local-download-source-hint'),
            style: TextStyle(
              color: context.appColors.textMuted,
              fontSize: 11,
              height: 1.3,
            ),
          ),
        ],
        if (_localDownloadSource ==
            TranscriptionModelDownloadSource.customMirror) ...[
          const SizedBox(height: AppSpacing.xs),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: _AsrField(
                  key: const ValueKey('settings-asr-local-mirror-url'),
                  controller: _localMirrorUrl,
                  label: l.settingsAsrLocalMirrorLabel,
                  hint: l.settingsAsrLocalMirrorHint,
                  errorText: _localMirrorError,
                  onChanged: (_) {
                    setState(() {
                      if (_localMirrorError != null) _localMirrorError = null;
                    });
                  },
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              OutlinedButton(
                key: const ValueKey('settings-asr-local-save-mirror'),
                style: const ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(
                    Size(0, AppLayout.controlMd),
                  ),
                ),
                onPressed: _busy
                    ? null
                    : () => unawaited(_saveLocalMirrorSettings()),
                child: Text(l.settingsAsrLocalSaveSettings),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.settingsAsrLocalMirrorHelp,
            style: TextStyle(
              color: context.appColors.textMuted,
              fontSize: 11,
              height: 1.3,
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        ValueListenableBuilder<TranscriptionEngineHealth>(
          valueListenable: _engineService.health,
          builder: (context, health, _) {
            final stateLabel = switch (health.state) {
              TranscriptionEngineState.stopped =>
                l.settingsAsrLocalEngineStateStopped,
              TranscriptionEngineState.starting =>
                l.settingsAsrLocalEngineStateStarting,
              TranscriptionEngineState.ready =>
                l.settingsAsrLocalEngineStateReady,
              TranscriptionEngineState.failed =>
                l.settingsAsrLocalEngineStateFailed,
            };
            return Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  l.settingsAsrLocalEngineStatus(stateLabel),
                  key: const ValueKey('settings-asr-local-engine-status'),
                  style: TextStyle(
                    color: context.appColors.textSecondary,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
                OutlinedButton(
                  key: const ValueKey('settings-asr-local-release'),
                  style: _localModelActionStyle,
                  onPressed:
                      (_releasingLocalEngine ||
                          health.state == TranscriptionEngineState.stopped)
                      ? null
                      : () => _releaseLocalEngine(l),
                  child: Text(l.settingsAsrLocalReleaseNow),
                ),
              ],
            );
          },
        ),
        const SizedBox(height: AppSpacing.xs),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              key: const ValueKey('settings-asr-manage-models'),
              onPressed: _busy
                  ? null
                  : () {
                      final savedMirror = _localMirrorUrl.text.trim();
                      unawaited(
                        showDialog<void>(
                          context: context,
                          builder: (_) => _AsrLocalModelsDialog(
                            modelStore: _modelStore,
                            engineService: _engineService,
                            currentModelId: _localModelId,
                            localEngineActive: _mode == _AsrModeChoice.local,
                            downloadSource: _localDownloadSource,
                            savedMirror: savedMirror,
                            profileBusy: () => _busy,
                            validateMirrorUrl: (url) =>
                                _validateLocalMirrorUrlValue(
                                  url,
                                  l,
                                  requiredWhenCustom: true,
                                ),
                            onDownloadSourceChanged: _selectDownloadSource,
                            onMirrorUrlChanged: (url) {
                              _localMirrorUrl.text = url;
                            },
                            onSaveMirror: (url) => _saveLocalMirrorSettings(
                              mirrorUrlOverride: url,
                              downloadSource:
                                  TranscriptionModelDownloadSource.customMirror,
                            ),
                            onSelectModel: (model) =>
                                _persistLocalEngineProfile(
                                  modelId: model.id,
                                  activate: true,
                                ),
                            onDownload: (model, {downloadSource, mirrorUrl}) =>
                                _downloadModel(
                                  model,
                                  downloadSourceOverride: downloadSource,
                                  mirrorUrlOverride: mirrorUrl,
                                ),
                            onCancel: _cancelModel,
                            onDelete: (model) => _confirmDeleteModel(model, l),
                          ),
                        ),
                      );
                    },
              icon: const Icon(Icons.tune, size: 16),
              label: Text(
                l.settingsAsrManageModels(
                  readyModels.length,
                  TranscriptionModelCatalog.models.length,
                ),
              ),
            ),
            OutlinedButton.icon(
              key: const ValueKey('settings-asr-manage-hotwords'),
              onPressed: _busy
                  ? null
                  : () {
                      unawaited(
                        showDialog<void>(
                          context: context,
                          builder: (_) => HotwordsDialog(
                            manualContext: _localContext.text,
                            onChanged: () {
                              if (!mounted) return;
                              setState(() {
                                _hotwordEnabledCount = HotwordStore
                                    .currentEntries
                                    .where((entry) => entry.enabled)
                                    .length;
                              });
                            },
                          ),
                        ),
                      );
                    },
              icon: const Icon(Icons.bookmarks_outlined, size: 16),
              label: Text(
                l.settingsAsrManageHotwords(_hotwordEnabledCount),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
        _buildLocalAdvanced(l),
      ],
    );
  }

  Widget _profileStatusBadge(
    AsrProfile profile,
    AppLocalizations l,
    _AsrControllerSnapshot c,
  ) {
    final supported = _adapterFor(profile.provider) != null;
    final String label;
    final Color color;
    if (!supported) {
      label = l.settingsAsrUnsupportedProfile;
      color = context.appColors.warning;
    } else {
      final status = c.statusFor(profile.id);
      if (status != AsrProfileCredentialStatus.complete) {
        label = l.settingsAsrStatusCredentialMissing;
        color = context.appColors.warning;
      } else if (profile.hasVerifiedAt) {
        label = l.settingsAsrStatusVerified;
        color = context.appColors.textSecondary;
      } else {
        label = l.settingsAsrStatusUnverified;
        color = context.appColors.textSecondary;
      }
    }
    return Text(
      label,
      key: ValueKey('settings-asr-profile-status-${profile.id}'),
      style: TextStyle(color: color, fontSize: 12, height: 1.3),
    );
  }

  Widget _profileRow(
    AsrProfile profile,
    AppLocalizations l,
    _AsrControllerSnapshot c,
  ) {
    final supported = _adapterFor(profile.provider) != null;
    final selected = _activeProfileId == profile.id;
    final status = c.statusFor(profile.id);
    final testing = _testingProfileId == profile.id;
    final deleting = _deletingProfileIds.contains(profile.id);
    final title = profile.label.trim().isEmpty
        ? _providerLabel(profile.provider, l)
        : profile.label;
    return Container(
      key: ValueKey('settings-asr-profile-${profile.id}'),
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          IconButton(
            key: ValueKey('settings-asr-profile-select-${profile.id}'),
            tooltip: selected
                ? l.settingsAsrProfileSelectedTooltip
                : l.settingsAsrProfileSelectTooltip,
            onPressed: (_busy || !supported)
                ? null
                : () => _selectAsrProfile(profile.id),
            icon: Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 20,
              color: selected ? context.appColors.accent : context.appColors.textMuted,
            ),
            constraints: const BoxConstraints.tightFor(
              width: AppLayout.controlMd,
              height: AppLayout.controlMd,
            ),
            padding: EdgeInsets.zero,
          ),
          const SizedBox(width: AppSpacing.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                _profileStatusBadge(profile, l, c),
              ],
            ),
          ),
          if (supported) ...[
            if (selected && status == AsrProfileCredentialStatus.complete)
              Flexible(
                child: Tooltip(
                  message: l.settingsAsrProfileTestTooltip,
                  child: TextButton(
                    key: ValueKey('settings-asr-profile-test-${profile.id}'),
                    style: const ButtonStyle(
                      minimumSize: WidgetStatePropertyAll(
                        Size(0, AppLayout.controlMd),
                      ),
                      padding: WidgetStatePropertyAll(
                        EdgeInsets.symmetric(horizontal: AppSpacing.xxs),
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: (_busy || _profilesBlocked)
                        ? null
                        : () => _testProfileRow(profile),
                    child: Text(
                      l.asrSettingsTestAction,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
              )
            else
              IconButton(
                key: ValueKey('settings-asr-profile-test-${profile.id}'),
                tooltip: l.settingsAsrProfileTestTooltip,
                onPressed: (_busy || _profilesBlocked || testing)
                    ? null
                    : () => _testProfileRow(profile),
                icon: testing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.graphic_eq, size: 18),
              ),
            IconButton(
              key: ValueKey('settings-asr-profile-edit-${profile.id}'),
              tooltip: l.settingsAsrProfileEditTooltip,
              onPressed: _busy
                  ? null
                  : () => _openProfileDialog(profile: profile),
              icon: const Icon(Icons.edit_outlined, size: 18),
            ),
          ],
          IconButton(
            key: ValueKey('settings-asr-profile-delete-${profile.id}'),
            tooltip: l.settingsAsrProfileDeleteTooltip,
            onPressed: (_busy || deleting)
                ? null
                : () => _deleteProfile(profile),
            icon: const Icon(Icons.delete_outline, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _buildCloudPanel(AppLocalizations l, _AsrControllerSnapshot c) {
    final cloud = _cloudProfiles;
    return Column(
      key: const ValueKey('settings-asr-cloud-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (cloud.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Text(
              l.settingsAsrNoProfiles,
              key: const ValueKey('settings-asr-no-profiles'),
              style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
            ),
          )
        else
          Container(
            key: const ValueKey('settings-asr-profile-list'),
            decoration: BoxDecoration(
              borderRadius: AppRadius.controlBorder,
              border: Border.all(color: context.appColors.border),
            ),
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < cloud.length; i++) ...[
                  if (i > 0) const Divider(height: 1),
                  _profileRow(cloud[i], l, c),
                ],
              ],
            ),
          ),
        const SizedBox(height: AppSpacing.xs),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const ValueKey('settings-asr-add'),
            style: const ButtonStyle(
              minimumSize: WidgetStatePropertyAll(
                Size(0, AppLayout.controlMd),
              ),
            ),
            onPressed: _busy ? null : () => _openProfileDialog(),
            icon: const Icon(Icons.add, size: 16),
            label: Text(l.settingsAsrAddProfile),
          ),
        ),
      ],
    );
  }

  Widget _buildAutoTranscribeRow(
    AppLocalizations l,
    _AsrControllerSnapshot c,
    ValueChanged<bool> onToggle,
    AsrServiceHealth health,
    String? detail,
  ) {
    final availability = _autoAvailability(c, l, health, detail);
    final reason = availability.reason;
    return Column(
      key: const ValueKey('settings-asr-auto-section'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSwitch(
          key: const ValueKey('settings-asr-auto-switch'),
          title: l.asrSettingsSwitchTitle,
          subtitle: l.settingsAsrAutoSubtitle,
          subtitleColor: context.appColors.textSecondary,
          value: c.enabled,
          onChanged:
              (c.enabled ||
                  availability.available ||
                  availability.canRetryToggle)
              ? onToggle
              : null,
        ),
        if (!availability.available && reason != null) ...[
          const SizedBox(height: AppSpacing.xs),
          Text(
            reason,
            key: const ValueKey('settings-asr-auto-reason'),
            style: TextStyle(
              color: context.appColors.textSecondary,
              fontSize: 12,
              height: 1.3,
            ),
          ),
          if (availability.canRecheck) ...[
            const SizedBox(height: AppSpacing.xs),
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton(
                key: const ValueKey('settings-asr-recheck-service'),
                style: const ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(
                    Size(0, AppLayout.controlMd),
                  ),
                ),
                onPressed: _busy ? null : _recheckAsrService,
                child: Text(l.settingsAsrRecheckService),
              ),
            ),
          ],
        ],
      ],
    );
  }

  _AsrControllerSnapshot _snapshotOf(RecorderController controller) {
    return _AsrControllerSnapshot(
      enabled: controller.asrEnabled,
      credentials: <String, AsrProfileCredentialStatus>{
        for (final profile in _profiles)
          profile.id: controller.asrProfileCredentialStatusFor(profile.id),
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<RecorderController, _AsrControllerSnapshot>(
      selector: (_, controller) => _snapshotOf(controller),
      builder: (context, c, _) {
        return ValueListenableBuilder<AsrServiceHealth>(
          valueListenable: AsrService.instance.health,
          builder: (context, health, _) {
            return ValueListenableBuilder<String?>(
              valueListenable: AsrService.instance.healthDetail,
              builder: (context, detail, _) {
                return ListenableBuilder(
                  listenable: _modelStore,
                  builder: (context, _) {
                    if (!_loaded) {
                      return const SizedBox.shrink();
                    }
                    final mode = _mode;
                    final states = <String, TranscriptionModelState>{
                      for (final model in TranscriptionModelCatalog.models)
                        model.id: _modelStore.stateOf(model),
                    };
                    final readyModels = TranscriptionModelCatalog.models
                        .where(
                          (model) =>
                              states[model.id]?.status ==
                              TranscriptionModelStatus.ready,
                        )
                        .toList(growable: false);
                    final defaultModel = _defaultTranscriptionModel();
                    final defaultState =
                        states[defaultModel.id] ??
                        _modelStore.stateOf(defaultModel);
                    return Column(
                      key: const ValueKey('settings-asr-hub'),
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _buildStatusBanners(l),
                        AdaptiveSegmented<_AsrModeChoice>(
                          controlKey: const ValueKey(
                            'settings-asr-mode-choice',
                          ),
                          segments: [
                            ButtonSegment<_AsrModeChoice>(
                              value: _AsrModeChoice.off,
                              label: Text(l.settingsAsrModeOff),
                            ),
                            ButtonSegment<_AsrModeChoice>(
                              value: _AsrModeChoice.local,
                              label: Text(l.settingsAsrModeLocal),
                            ),
                            ButtonSegment<_AsrModeChoice>(
                              value: _AsrModeChoice.cloud,
                              label: Text(l.settingsAsrModeCloud),
                            ),
                          ],
                          selected: {mode},
                          showSelectedIcon: false,
                          onSelectionChanged: _busy
                              ? null
                              : (selection) {
                                  if (selection.isNotEmpty) {
                                    unawaited(_selectMode(selection.first));
                                  }
                                },
                        ),
                        const SizedBox(height: AppSpacing.sm),
                        if (mode == _AsrModeChoice.off)
                          Text(
                            l.settingsAsrOffNote,
                            key: const ValueKey('settings-asr-off-note'),
                            style: TextStyle(
                              color: context.appColors.textSecondary,
                              fontSize: 12,
                              height: 1.3,
                            ),
                          )
                        else ...[
                          if (mode == _AsrModeChoice.local)
                            _buildLocalPanel(
                              l,
                              defaultState,
                              readyModels,
                            )
                          else
                            _buildCloudPanel(l, c),
                          const SizedBox(height: AppSpacing.md),
                          const Divider(height: 1),
                          const SizedBox(height: AppSpacing.sm),
                          _buildAutoTranscribeRow(
                            l,
                            c,
                            (value) => context
                                .read<RecorderController>()
                                .setAsrEnabled(value),
                            health,
                            detail,
                          ),
                        ],
                      ],
                    );
                  },
                );
              },
            );
          },
        );
      },
    );
  }
}

String _asrHealthSubtitle(
  AsrServiceHealth health,
  String? detail, {
  required bool configured,
  required AppLocalizations l,
}) {
  if (!configured) {
    return detail ?? l.asrSettingsSubtitleUnconfigured;
  }
  switch (health) {
    case AsrServiceHealth.unknown:
      return l.asrSettingsLoadingConfig;
    case AsrServiceHealth.unavailable:
      return detail ?? l.asrSettingsSubtitleUnavailable;
    case AsrServiceHealth.starting:
      return detail ?? l.asrSettingsSubtitleStarting;
    case AsrServiceHealth.ready:
      return detail ?? l.asrSettingsSubtitleReady;
    case AsrServiceHealth.failed:
      return detail ?? l.asrSettingsSubtitleFailed;
    case AsrServiceHealth.stopped:
      return l.asrSettingsSubtitleStopped;
  }
}

/// Read-only outcome of one 「发送测试音频」 upload.
///
/// Success renders the recognized text as [SelectableText]; every other kind
/// renders the fixed explanation only, so a server body or the API key can
/// never appear here.
class _AsrTestResultPanel extends StatelessWidget {
  const _AsrTestResultPanel({required this.result});

  final AsrTranscriptionTestResult result;

  @override
  Widget build(BuildContext context) {
    final success = result.isSuccess;
    final text = result.text ?? '';
    return Column(
      key: const ValueKey('settings-asr-test-result'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (success && text.isNotEmpty)
          ConstrainedBox(
            key: const ValueKey('settings-asr-test-result-scroll'),
            constraints: const BoxConstraints(
              maxHeight: AppLayout.resultScrollMaxHeight,
            ),
            child: SingleChildScrollView(
              child: SelectableText(
                text,
                style: TextStyle(
                  color: context.appColors.textPrimary,
                  fontSize: 13,
                  height: 1.35,
                ),
              ),
            ),
          )
        else
          Text(
            result.message,
            style: TextStyle(
              color: success ? context.appColors.textSecondary : context.appColors.warning,
              fontSize: 12,
              height: 1.3,
            ),
          ),
        if (success)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xxs),
            child: Text(
              context.l10n.asrSettingsTestResultHint,
              style: TextStyle(
                color: context.appColors.textMuted,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
      ],
    );
  }
}

/// Text controller that can conceal its rendered text while the field is
/// temporarily built without native obscuring.
class _MaskableTextEditingController extends TextEditingController {
  bool mask = false;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    if (!mask || value.text.isEmpty) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }
    return TextSpan(style: style, text: '•' * value.text.length);
  }
}

class _AsrField extends StatefulWidget {
  const _AsrField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
    this.obscureText = false,
    this.keyboardType,
    this.errorText,
    this.onChanged,
    this.suffixIcon,
    this.enabled = true,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final bool obscureText;
  final TextInputType? keyboardType;
  final String? errorText;
  final ValueChanged<String>? onChanged;
  final Widget? suffixIcon;
  final bool enabled;

  @override
  State<_AsrField> createState() => _AsrFieldState();
}

class _AsrFieldState extends State<_AsrField> {
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _focusNode.addListener(_onFocusChanged);
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    _focusNode.dispose();
    super.dispose();
  }

  void _onFocusChanged() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final focused = _focusNode.hasFocus;
    final negotiable = controller is _MaskableTextEditingController;
    final maskedHidden = negotiable && widget.obscureText && focused;
    final builtInObscure = widget.obscureText && !maskedHidden;
    final allowMultiline =
        negotiable &&
        !builtInObscure &&
        (focused || controller.text.contains('\n'));
    if (controller is _MaskableTextEditingController) {
      controller.mask = maskedHidden;
    }
    final errorText = widget.errorText;
    final onChanged = widget.onChanged;
    final suffixIcon = widget.suffixIcon;
    return TextField(
      controller: controller,
      focusNode: _focusNode,
      enabled: widget.enabled,
      obscureText: builtInObscure,
      maxLines: allowMultiline ? null : 1,
      enableSuggestions: !maskedHidden,
      autocorrect: !maskedHidden,
      keyboardType: widget.keyboardType,
      onChanged: onChanged,
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        isDense: true,
        label: Tooltip(
          message: widget.label,
          child: Text(
            widget.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        hintText: widget.hint,
        hintMaxLines: 1,
        errorText: errorText,
        errorMaxLines: 3,
        hintStyle: const TextStyle(fontSize: 12),
        border: const OutlineInputBorder(borderRadius: AppRadius.controlBorder),
        suffixIcon: suffixIcon,
        suffixIconConstraints: suffixIcon == null
            ? null
            : const BoxConstraints(
                minWidth: AppLayout.controlMd,
                minHeight: AppLayout.controlMd,
              ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.sm,
        ),
      ),
    );
  }
}
