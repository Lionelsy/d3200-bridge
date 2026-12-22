part of '../settings_screen.dart';

const TextStyle _localModelMetaStyle = TextStyle(
  color: AppColors.textSecondary,
  fontSize: 11,
  height: 1.3,
);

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
  final repo = model.repo.trim();
  if (repo.isEmpty) return model.id;
  final revision = model.revision.trim();
  if (revision.isEmpty) return repo;
  final short = revision.length > 12 ? revision.substring(0, 12) : revision;
  return '$repo@$short';
}

String? _localModelTierLabel(String tier, AppLocalizations l) {
  return switch (tier.trim().toLowerCase()) {
    'lightweight' => l.settingsAsrLocalTierLightweight,
    'default' => l.settingsAsrLocalTierDefault,
    'flagship' => l.settingsAsrLocalTierFlagship,
    'dialect' || 'cantonese' => l.settingsAsrLocalTierDialect,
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

/// 「实时转写」：用户自建 ASR 服务（URL + API Key + 模型 + 语言）。
///
/// The Hub also manages the built-in local engine group: the curated models
/// from [TranscriptionModelCatalog], download/verify/cancel/resume/
/// delete actions backed by [TranscriptionModelStore], and the fixed
/// `p_local_engine` profile saved through the existing controller profile
/// APIs. Model names, licenses and checksums come from the catalog only.
class _AsrSection extends StatefulWidget {
  const _AsrSection({this.modelStore, this.engineService});

  final TranscriptionModelStore? modelStore;
  final TranscriptionEngineService? engineService;

  @override
  State<_AsrSection> createState() => _AsrSectionState();
}

class _AsrSectionState extends State<_AsrSection> {
  final TextEditingController _baseUrl = TextEditingController();
  final _MaskableTextEditingController _apiKey =
      _MaskableTextEditingController();
  final TextEditingController _model = TextEditingController();
  final TextEditingController _language = TextEditingController();
  final TextEditingController _chunkSeconds = TextEditingController();
  final TextEditingController _timeoutMs = TextEditingController();

  // Profile hub/editor state.
  final TextEditingController _label = TextEditingController();
  final _MaskableTextEditingController _appId =
      _MaskableTextEditingController();
  final _MaskableTextEditingController _apiSecret =
      _MaskableTextEditingController();
  final _MaskableTextEditingController _accessToken =
      _MaskableTextEditingController();
  final TextEditingController _resourceId = TextEditingController();
  final TextEditingController _extraOptionName = TextEditingController();
  final TextEditingController _extraOptionValue = TextEditingController();
  final TextEditingController _localMirrorUrl = TextEditingController();
  final TextEditingController _localIdleSeconds = TextEditingController();
  final TextEditingController _localContext = TextEditingController();

  String? _localMirrorError;
  String? _localIdleError;
  final Set<String> _localDeleteBusy = <String>{};
  final Set<String> _localCancelBusy = <String>{};
  bool _releasingLocalEngine = false;

  TranscriptionModelStore get _modelStore =>
      widget.modelStore ?? TranscriptionModelStore.instance;

  TranscriptionEngineService get _engineService =>
      widget.engineService ?? TranscriptionEngineService.instance;

  AsrMode _mode = AsrMode.auto;
  AsrApiProtocol _protocol = AsrApiProtocol.openAi;
  AsrSettings _settings = const AsrSettings();
  bool _loaded = false;
  bool _saving = false;
  bool _probing = false;
  bool _clearKey = false;
  bool _apiKeyVisible = false;

  String _baselineUrl = '';
  String _baselineModel = '';
  String _baselineLanguage = '';
  AsrMode _baselineMode = AsrMode.auto;
  AsrApiProtocol _baselineProtocol = AsrApiProtocol.openAi;
  String _baselineChunk = '${AsrSettings.defaultChunkSeconds}';
  String _baselineTimeout = '${AsrSettings.defaultTimeoutMs}';

  // Profile hub list/editor state.
  List<AsrProfile> _profiles = <AsrProfile>[];
  String? _activeProfileId;
  String? _editingProfileId;
  String? _draftProfileId;
  String _provider = AsrProviderIds.openAi;
  String _authMode = 'appKey';
  String _fileMode = 'auto';
  String _fieldProfile = 'openai';
  String _languageField = '';
  bool _profileEditMode = false;
  bool _editorOpen = true;
  bool _profilesUnsupported = false;
  bool _profilesCorrupt = false;
  bool _profilesBlocked = false;
  bool _showAddPicker = false;
  Map<String, Object?> _legacyOptions = <String, Object?>{};
  String _baselineLabel = '';
  String _baselineProvider = AsrProviderIds.openAi;
  String _baselineResourceId = '';
  String _baselineAuthMode = 'appKey';
  String _baselineFileMode = 'auto';
  String _baselineFieldProfile = 'openai';
  String _baselineLanguageField = '';

  bool get _isDirty {
    if (!_loaded) return false;
    return _baseUrl.text != _baselineUrl ||
        _model.text != _baselineModel ||
        _language.text != _baselineLanguage ||
        _mode != _baselineMode ||
        _protocol != _baselineProtocol ||
        _chunkSeconds.text.trim() != _baselineChunk ||
        _timeoutMs.text.trim() != _baselineTimeout ||
        (_profileEditMode &&
            (_label.text != _baselineLabel ||
                _provider != _baselineProvider ||
                _resourceId.text.trim() != _baselineResourceId ||
                _authMode != _baselineAuthMode ||
                _fileMode != _baselineFileMode ||
                _fieldProfile != _baselineFieldProfile ||
                _languageField != _baselineLanguageField ||
                _appId.text.trim().isNotEmpty ||
                _apiSecret.text.trim().isNotEmpty ||
                _accessToken.text.trim().isNotEmpty)) ||
        _apiKey.text.trim().isNotEmpty ||
        _clearKey;
  }

  /// A 「发送测试音频」 upload is in flight. Buttons that would change the
  /// configuration, probe or start a second upload are disabled meanwhile; the
  /// master switch stays live because it only toggles the asrEnabled lifecycle.
  bool _testing = false;

  /// Last upload-test outcome, rendered under the form. Null hidden.
  AsrTranscriptionTestResult? _testResult;

  /// Whether the API Key field currently holds a new key. A non-empty field
  /// means the next save overwrites instead of clearing, so the clear/undo
  /// area is hidden while it is true.
  bool _apiKeyHasText = false;
  String? _apiKeyError;
  String? _chunkError;
  String? _timeoutError;

  @override
  void initState() {
    super.initState();
    // Local-only config load. No probe, no process: the switch availability is
    // derived from whether a valid service URL is configured.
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
    _baseUrl.dispose();
    _apiKey.dispose();
    _model.dispose();
    _language.dispose();
    _chunkSeconds.dispose();
    _timeoutMs.dispose();
    _label.dispose();
    _appId.dispose();
    _apiSecret.dispose();
    _accessToken.dispose();
    _resourceId.dispose();
    _extraOptionName.dispose();
    _extraOptionValue.dispose();
    _localMirrorUrl.dispose();
    _localIdleSeconds.dispose();
    _localContext.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final controller = context.read<RecorderController>();
    final settings = await controller.loadAsrSettings();
    AsrProfilesDocument doc;
    try {
      doc = await controller.loadAsrProfiles();
    } catch (_) {
      doc = AsrProfilesDocument.empty;
    }
    if (!mounted) return;
    final legacyId = AsrProfileStoreLimits.legacyProfileId;
    final active = doc.activeProfile;
    final legacy = doc.profileById(legacyId);
    AsrProfile? formProfile;
    if (active != null) {
      formProfile = active;
    } else if (doc.migratedLegacy && legacy != null) {
      // A freshly migrated legacy config stays editable in the legacy form
      // even when activeProfileId is null (enabled=false).
      formProfile = legacy;
    }
    final useProfileEditor =
        formProfile != null &&
        (formProfile.id != legacyId ||
            (formProfile.provider != AsrProviderIds.openAi &&
                formProfile.provider != AsrProviderIds.inference));
    final loadedMode = settings.protocol == AsrApiProtocol.inference
        ? AsrMode.batch
        : settings.mode;
    final editorOpen = formProfile == null || formProfile.id == legacyId;
    final provider = useProfileEditor
        ? formProfile.provider
        : settings.protocol == AsrApiProtocol.inference
        ? AsrProviderIds.inference
        : AsrProviderIds.openAi;
    final initialResource =
        formProfile?.optionString('resourceId') ??
        (provider == AsrProviderIds.doubaoStream
            ? 'volc.seedasr.sauc.duration'
            : '');
    final initialAuth =
        formProfile?.optionString('authMode') ?? _defaultAuthModeFor(provider);
    final initialFileMode = formProfile?.optionString('fileMode') ?? 'auto';
    final initialFieldProfile =
        formProfile?.optionString('fieldProfile') ??
        (provider == AsrProviderIds.openAi ? 'openai' : '');
    final initialLanguageField =
        formProfile?.optionString(AsrOpenAiAdapter.languageFieldOption) ?? '';
    final label = formProfile?.label ?? '';
    final baseUrl = useProfileEditor ? formProfile.baseUrl : settings.baseUrl;
    final model = useProfileEditor ? formProfile.model : settings.model;
    final language = useProfileEditor
        ? formProfile.language
        : settings.language;
    final chunkSeconds = useProfileEditor
        ? formProfile.chunkSeconds
        : settings.chunkSeconds;
    final timeoutMs = useProfileEditor
        ? formProfile.timeoutMs
        : settings.timeoutMs;
    final mode = useProfileEditor
        ? (provider == AsrProviderIds.inference
              ? AsrMode.batch
              : formProfile.mode)
        : loadedMode;
    final protocol = provider == AsrProviderIds.inference
        ? AsrApiProtocol.inference
        : AsrApiProtocol.openAi;
    final localEngine = doc.profileById(AsrLocalEngineOptions.profileId);
    _localIdleSeconds.text = localEngine == null
        ? '${AsrLocalEngineOptions.defaultIdleTimeoutSeconds}'
        : '${AsrLocalEngineProfile.idleTimeoutSecondsOf(localEngine)}';
    _localMirrorUrl.text =
        localEngine
            ?.optionString(AsrLocalEngineOptions.optionMirrorUrl)
            ?.trim() ??
        '';
    _localContext.text =
        localEngine
            ?.optionString(AsrLocalEngineOptions.optionContext)
            ?.trim() ??
        '';
    setState(() {
      _settings = settings;
      _profiles = List<AsrProfile>.from(doc.profiles);
      _activeProfileId = doc.activeProfileId;
      _profilesUnsupported = doc.unsupportedSchema;
      _profilesCorrupt = doc.corrupt;
      _profilesBlocked = controller.asrProfilesBlocked;
      _editingProfileId = formProfile?.id;
      _draftProfileId = null;
      _profileEditMode = useProfileEditor;
      _editorOpen = editorOpen;
      _provider = provider;
      _label.text = label;
      _baseUrl.text = baseUrl;
      _model.text = model;
      _language.text = language;
      _chunkSeconds.text = '$chunkSeconds';
      _timeoutMs.text = '$timeoutMs';
      _mode = mode;
      _protocol = protocol;
      _resourceId.text = initialResource;
      _authMode = initialAuth;
      _fileMode = initialFileMode;
      _fieldProfile = initialFieldProfile;
      _languageField = initialLanguageField;
      _extraOptionName.clear();
      _extraOptionValue.clear();
      _legacyOptions = <String, Object?>{...?formProfile?.options};
      _apiKeyHasText = false;
      _apiKeyVisible = false;
      _baselineLabel = label;
      _baselineProvider = provider;
      _baselineResourceId = initialResource;
      _baselineAuthMode = initialAuth;
      _baselineFileMode = initialFileMode;
      _baselineFieldProfile = initialFieldProfile;
      _baselineLanguageField = initialLanguageField;
      _baselineUrl = baseUrl;
      _baselineModel = model;
      _baselineLanguage = language;
      _baselineMode = mode;
      _baselineProtocol = protocol;
      _baselineChunk = '$chunkSeconds';
      _baselineTimeout = '$timeoutMs';
      _apiKey.clear();
      _appId.clear();
      _apiSecret.clear();
      _accessToken.clear();
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
      _localMirrorError = null;
      _localIdleError = null;
      _clearKey = false;
      _testResult = null;
      _loaded = true;
    });
  }

  /// Copies one preset into the form. This is a pure form fill: it never
  /// writes the settings file, never probes and never touches the API key,
  /// clear-key mark, chunk length or timeout. [AsrPreset.language] decides
  /// whether the language field is cleared (`''`) or preserved (`null`).
  void _applyPreset(AsrPreset preset) {
    setState(() {
      _baseUrl.text = preset.baseUrl;
      _model.text = preset.model;
      _protocol = preset.protocol;
      _provider = preset.protocol == AsrApiProtocol.inference
          ? AsrProviderIds.inference
          : AsrProviderIds.openAi;
      _mode = preset.protocol == AsrApiProtocol.inference
          ? AsrMode.batch
          : preset.mode;
      final language = preset.language;
      if (language != null) _language.text = language;
      _legacyOptions = <String, Object?>{...preset.options};
      _testResult = null;
    });
  }

  /// Switching to the native `/inference` protocol locks the transport to
  /// batch; switching back to OpenAI-compatible re-enables the mode selector.
  void _onProtocolChanged(AsrApiProtocol protocol) {
    setState(() {
      _protocol = protocol;
      if (protocol == AsrApiProtocol.inference) {
        _mode = AsrMode.batch;
        _provider = AsrProviderIds.inference;
      } else if (_provider == AsrProviderIds.inference) {
        _provider = AsrProviderIds.openAi;
      }
      _testResult = null;
    });
  }

  // ── Profile Hub helpers ────────────────────────────────────────────

  static String _defaultAuthModeFor(String providerId) {
    if (providerId == AsrProviderIds.doubaoStream) return 'appKey';
    if (providerId == AsrProviderIds.openAi) return 'apiKey';
    return 'default';
  }

  static bool _isAuthNone(String authMode) =>
      authMode == AsrSecretSchema.authModeNone;

  String _providerLabel(String providerId, AppLocalizations l) {
    return switch (providerId) {
      AsrProviderIds.openAi => l.settingsAsrProviderOpenAi,
      AsrProviderIds.inference => l.settingsAsrProviderInference,
      AsrProviderIds.doubaoStream => l.settingsAsrProviderDoubao,
      AsrProviderIds.xfyunIat => l.settingsAsrProviderXfyunIat,
      AsrProviderIds.xfyunLfasr => l.settingsAsrProviderXfyunLfasr,
      AsrProviderIds.xfyunRtasr => l.settingsAsrProviderXfyunRtasr,
      AsrProviderIds.dashscopeParaformer =>
        l.settingsAsrProviderDashscopeParaformer,
      AsrProviderIds.dashscopeQwenAsr =>
        l.settingsAsrProviderDashscopeQwenAsr,
      AsrProviderIds.deepgramNova => l.settingsAsrProviderDeepgram,
      AsrProviderIds.elevenLabsScribe => l.settingsAsrProviderElevenLabs,
      AsrProviderIds.togetherRealtime =>
        l.settingsAsrProviderTogetherRealtime,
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
      'doubao' => l.settingsAsrProviderDoubao,
      'xfyunIat' => l.settingsAsrProviderXfyunIat,
      'xfyunLfasr' => l.settingsAsrProviderXfyunLfasr,
      'xfyunRtasr' => l.settingsAsrProviderXfyunRtasr,
      'dashscopeParaformer' => l.settingsAsrProviderDashscopeParaformer,
      'dashscopeQwenAsr' => l.settingsAsrProviderDashscopeQwenAsr,
      'deepgramNova' => l.settingsAsrProviderDeepgram,
      'elevenLabsScribe' => l.settingsAsrProviderElevenLabs,
      'togetherRealtime' => l.settingsAsrProviderTogetherRealtime,
      _ => entry.label,
    };
  }

  bool _isLocalProfile(AsrProfile profile) =>
      profile.provider == AsrProviderIds.inference;

  bool _isCloudProvider(String providerId) =>
      providerId != AsrProviderIds.inference;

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
    if (adapter?.capabilities.requiresBaseUrl ?? false) {
      return raw.isNotEmpty;
    }
    if (raw.isEmpty && profile.id == AsrProfileStoreLimits.legacyProfileId) {
      return false;
    }
    return true;
  }

  AsrProviderAdapter? _adapterFor(String providerId) =>
      AsrProviderRegistry.byId(providerId);

  Set<String> _visibleSecretFields() {
    final adapter = _adapterFor(_provider);
    if (adapter == null) return <String>{AsrSecretFields.apiKey};
    final schema = adapter.secretSchema;
    final modeName = schema.modes.containsKey(_authMode)
        ? _authMode
        : schema.defaultMode;
    final fields = schema.modes[modeName]?.fields ?? const <String>{};
    if (_provider == AsrProviderIds.inference) return <String>{};
    if (_provider == AsrProviderIds.openAi) {
      if (_isAuthNone(_authMode)) return <String>{};
      return fields.contains(AsrSecretFields.apiKey)
          ? <String>{AsrSecretFields.apiKey}
          : const <String>{};
    }
    return fields;
  }

  bool _optionSupported(String optionKey) {
    final adapter = _adapterFor(_provider);
    if (adapter == null) return false;
    if (optionKey == 'authMode' && adapter.secretSchema.modes.length > 1) {
      return true;
    }
    if (optionKey == 'fieldProfile' && _provider == AsrProviderIds.openAi) {
      return true;
    }
    return adapter.secretSchema.optionFields.containsKey(optionKey);
  }

  String _privacyHostForForm(String providerId) {
    final raw = _baseUrl.text.trim();
    if (raw.isNotEmpty) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.host.isNotEmpty) return uri.host;
    }
    return switch (providerId) {
      AsrProviderIds.openAi => 'api.openai.com',
      AsrProviderIds.doubaoStream => 'openspeech.bytedance.com',
      AsrProviderIds.xfyunIat => 'iat-api.xfyun.cn',
      AsrProviderIds.xfyunLfasr => 'raasr.xfyun.cn',
      AsrProviderIds.xfyunRtasr => 'rtasr.xfyun.cn',
      AsrProviderIds.dashscopeParaformer => 'dashscope.aliyuncs.com',
      AsrProviderIds.dashscopeQwenAsr => 'dashscope.aliyuncs.com',
      AsrProviderIds.deepgramNova => 'api.deepgram.com',
      AsrProviderIds.elevenLabsScribe => 'api.elevenlabs.io',
      AsrProviderIds.togetherRealtime => 'api.together.ai',
      AsrProviderIds.inference => '127.0.0.1',
      _ => providerId,
    };
  }

  void _captureBaselines() {
    _baselineLabel = _label.text;
    _baselineProvider = _provider;
    _baselineResourceId = _resourceId.text.trim();
    _baselineAuthMode = _authMode;
    _baselineFileMode = _fileMode;
    _baselineFieldProfile = _fieldProfile;
    _baselineLanguageField = _languageField;
    _baselineUrl = _baseUrl.text;
    _baselineModel = _model.text;
    _baselineLanguage = _language.text;
    _baselineMode = _mode;
    _baselineProtocol = _protocol;
    _baselineChunk = _chunkSeconds.text.trim();
    _baselineTimeout = _timeoutMs.text.trim();
  }

  void _setProviderDefaults(String providerId, {bool clearSecrets = false}) {
    _provider = providerId;
    if (providerId == AsrProviderIds.inference) {
      _protocol = AsrApiProtocol.inference;
      _mode = AsrMode.batch;
    } else if (providerId == AsrProviderIds.doubaoStream ||
        providerId == AsrProviderIds.xfyunIat) {
      _protocol = AsrApiProtocol.openAi;
      _mode = AsrMode.stream;
    } else if (providerId == AsrProviderIds.xfyunRtasr ||
        providerId == AsrProviderIds.dashscopeParaformer ||
        providerId == AsrProviderIds.deepgramNova ||
        providerId == AsrProviderIds.togetherRealtime) {
      _protocol = AsrApiProtocol.openAi;
      _mode = AsrMode.stream;
    } else if (providerId == AsrProviderIds.xfyunLfasr ||
        providerId == AsrProviderIds.dashscopeQwenAsr ||
        providerId == AsrProviderIds.elevenLabsScribe) {
      _protocol = AsrApiProtocol.openAi;
      _mode = AsrMode.batch;
    } else {
      _protocol = AsrApiProtocol.openAi;
      if (_mode == AsrMode.stream) _mode = AsrMode.batch;
    }
    _authMode = _defaultAuthModeFor(providerId);
    _fileMode = 'auto';
    _fieldProfile = providerId == AsrProviderIds.openAi ? 'openai' : '';
    _languageField = '';
    _resourceId.text = providerId == AsrProviderIds.doubaoStream
        ? 'volc.seedasr.sauc.duration'
        : '';
    if (clearSecrets) {
      _apiKey.clear();
      _appId.clear();
      _apiSecret.clear();
      _accessToken.clear();
      _apiKeyHasText = false;
      _apiKeyVisible = false;
      _clearKey = false;
    }
  }

  void _populateFromProfile(AsrProfile profile, {required bool editMode}) {
    final isInference = profile.provider == AsrProviderIds.inference;
    setState(() {
      _editingProfileId = profile.id;
      _draftProfileId = null;
      _profileEditMode = editMode;
      _editorOpen = true;
      _provider = profile.provider;
      _label.text = profile.label;
      _baseUrl.text = profile.baseUrl;
      _model.text = profile.model;
      _language.text = profile.language;
      _chunkSeconds.text = '${profile.chunkSeconds}';
      _timeoutMs.text = '${profile.timeoutMs}';
      _mode = isInference ? AsrMode.batch : profile.mode;
      _protocol = isInference
          ? AsrApiProtocol.inference
          : AsrApiProtocol.openAi;
      _authMode =
          profile.optionString('authMode') ??
          _defaultAuthModeFor(profile.provider);
      _fileMode = profile.optionString('fileMode') ?? 'auto';
      _fieldProfile =
          profile.optionString('fieldProfile') ??
          (profile.provider == AsrProviderIds.openAi ? 'openai' : '');
      _languageField =
          profile.optionString(AsrOpenAiAdapter.languageFieldOption) ?? '';
      _resourceId.text =
          profile.optionString('resourceId') ??
          (profile.provider == AsrProviderIds.doubaoStream
              ? 'volc.seedasr.sauc.duration'
              : '');
      _apiKey.clear();
      _appId.clear();
      _apiSecret.clear();
      _accessToken.clear();
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
      _clearKey = false;
      _apiKeyHasText = false;
      _apiKeyVisible = false;
      _testResult = null;
      _captureBaselines();
    });
  }

  Future<void> _selectAsrProfile(String? profileId) async {
    if (_saving || _probing || _testing) return;
    final controller = context.read<RecorderController>();
    final ok = await controller.setActiveAsrProfile(profileId);
    if (!mounted) return;
    if (!ok) {
      _showSnack(context.l10n.settingsAsrProfileNotFound);
      return;
    }
    final profiles = controller.asrProfiles;
    setState(() {
      _activeProfileId = profileId;
      _profilesBlocked = controller.asrProfilesBlocked;
      if (profiles.isNotEmpty || profileId == null) {
        _profiles = List<AsrProfile>.from(profiles);
      }
    });
  }

  Future<void> _showAddServicePicker() async {
    if (_saving || _probing || _testing) return;
    setState(() => _showAddPicker = true);
    final l = context.l10n;
    AsrProviderCatalogEntry? selected;
    try {
      selected = await showDialog<AsrProviderCatalogEntry>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          key: const ValueKey('settings-asr-add-dialog'),
          title: Text(l.settingsAsrAddProfile),
          content: SizedBox(
            width: 380,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  for (final entry in transcriptionProviderCatalog)
                    ListTile(
                      key: ValueKey('settings-asr-preset-${entry.id}'),
                      dense: true,
                      title: Text(_catalogEntryLabel(entry, l)),
                      subtitle: Text(_providerLabel(entry.providerId, l)),
                      onTap: () => Navigator.of(dialogContext).pop(entry),
                    ),
                ],
              ),
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: Text(l.commonCancel),
            ),
          ],
        ),
      );
    } finally {
      if (mounted) setState(() => _showAddPicker = false);
    }
    if (!mounted || selected == null) return;
    _applyCatalogEntry(selected);
  }

  void _applyCatalogEntry(AsrProviderCatalogEntry entry) {
    final l = context.l10n;
    final controller = context.read<RecorderController>();
    final id = controller.generateAsrProfileId();
    setState(() {
      _draftProfileId = id;
      _editingProfileId = null;
      _profileEditMode = true;
      _editorOpen = true;
      _provider = entry.providerId;
      _label.text = _catalogEntryLabel(entry, l);
      _baseUrl.text = entry.baseUrl;
      _model.text = entry.model;
      final language = entry.language;
      if (language != null) _language.text = language;
      _protocol = entry.protocol;
      _mode = entry.protocol == AsrApiProtocol.inference
          ? AsrMode.batch
          : entry.mode;
      _chunkSeconds.text = '${AsrSettings.defaultChunkSeconds}';
      _timeoutMs.text = '${AsrSettings.defaultTimeoutMs}';
      _resourceId.text =
          (entry.options['resourceId'] as String?) ??
          (entry.providerId == AsrProviderIds.doubaoStream
              ? 'volc.seedasr.sauc.duration'
              : '');
      _authMode =
          (entry.options['authMode'] as String?) ??
          _defaultAuthModeFor(entry.providerId);
      _fileMode = (entry.options['fileMode'] as String?) ?? 'auto';
      _fieldProfile =
          (entry.options['fieldProfile'] as String?) ??
          (entry.providerId == AsrProviderIds.openAi ? 'openai' : '');
      _languageField =
          (entry.options[AsrOpenAiAdapter.languageFieldOption] as String?) ??
          '';
      _apiKey.clear();
      _appId.clear();
      _apiSecret.clear();
      _accessToken.clear();
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
      _clearKey = false;
      _apiKeyHasText = false;
      _apiKeyVisible = false;
      _testResult = null;
      _captureBaselines();
    });
  }

  AsrSecretBundle _secretBundleFromForm() {
    final raw = AsrSecretBundle(
      apiKey: _apiKey.text.trim(),
      appId: _appId.text.trim(),
      apiSecret: _apiSecret.text.trim(),
      accessToken: _accessToken.text.trim(),
    );
    if (!_profileEditMode) return raw;
    return raw.filteredTo(_visibleSecretFields());
  }

  AsrProfile _profileFromForm(AppLocalizations l, {String? id}) {
    final resolvedId =
        id ??
        _editingProfileId ??
        _draftProfileId ??
        context.read<RecorderController>().generateAsrProfileId();
    AsrProfile? existing;
    for (final profile in _profiles) {
      if (profile.id == resolvedId) {
        existing = profile;
        break;
      }
    }
    final options = <String, Object?>{...?existing?.options};
    switch (_provider) {
      case AsrProviderIds.doubaoStream:
        final resource = _resourceId.text.trim();
        options['resourceId'] = resource.isEmpty
            ? 'volc.seedasr.sauc.duration'
            : resource;
        options['authMode'] = _authMode;
      case AsrProviderIds.xfyunLfasr:
        options['fileMode'] = _fileMode;
      case AsrProviderIds.openAi:
        if (_fieldProfile.isNotEmpty) {
          options['fieldProfile'] = _fieldProfile;
        }
        final languageField = _languageField.trim();
        if (languageField.isNotEmpty) {
          options[AsrOpenAiAdapter.languageFieldOption] = languageField;
        } else {
          options.remove(AsrOpenAiAdapter.languageFieldOption);
        }
        if (_isAuthNone(_authMode)) {
          options[AsrSecretSchema.authModeOption] =
              AsrSecretSchema.authModeNone;
        } else {
          options.remove(AsrSecretSchema.authModeOption);
        }
      default:
        if (_fieldProfile.isNotEmpty) {
          options['fieldProfile'] = _fieldProfile;
        }
    }
    final label = _label.text.trim().isEmpty
        ? _providerLabel(_provider, l)
        : _label.text.trim();
    return AsrProfile(
      id: resolvedId,
      label: label,
      provider: _provider,
      baseUrl: _baseUrl.text.trim(),
      model: _model.text.trim(),
      language: _language.text.trim(),
      mode: _provider == AsrProviderIds.inference ? AsrMode.batch : _mode,
      chunkSeconds:
          int.tryParse(_chunkSeconds.text.trim()) ??
          AsrSettings.defaultChunkSeconds,
      timeoutMs:
          int.tryParse(_timeoutMs.text.trim()) ?? AsrSettings.defaultTimeoutMs,
      options: options,
      secretRef: existing?.secretRef,
      verifiedAt: existing?.verifiedAt,
    );
  }

  String? _validateChunkTimeout(AppLocalizations l) {
    final chunk = int.tryParse(_chunkSeconds.text.trim());
    final timeout = int.tryParse(_timeoutMs.text.trim());
    final chunkError =
        chunk == null ||
            chunk < AsrSettings.minChunkSeconds ||
            chunk > AsrSettings.maxChunkSeconds
        ? l.asrSettingsChunkRangeError(
            AsrSettings.minChunkSeconds,
            AsrSettings.maxChunkSeconds,
            AsrSettings.defaultChunkSeconds,
          )
        : null;
    final timeoutError = _timeoutValidationError(timeout, l);
    if (chunkError == null && timeoutError == null) return null;
    setState(() {
      _apiKeyError = null;
      _chunkError = chunkError;
      _timeoutError = timeoutError;
    });
    return chunkError ?? timeoutError;
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _saveProfile() async {
    if (_saving || _probing || _testing) return;
    final l = context.l10n;
    final validation = _validateChunkTimeout(l);
    if (validation != null) {
      _showSnack(l.asrSettingsUnsavedSnack(validation));
      return;
    }
    final secret = _secretBundleFromForm();
    if (!secret.isValid) {
      _showSnack(l.settingsAsrProfileInvalidSecret);
      return;
    }
    final rawUrl = _baseUrl.text.trim();
    if (rawUrl.isNotEmpty && normalizedAsrBaseUrl(rawUrl) == null) {
      _showSnack(l.asrErrorInvalidUrl);
      return;
    }
    final adapter = _adapterFor(_provider);
    if ((adapter?.capabilities.requiresBaseUrl ?? false) && rawUrl.isEmpty) {
      _showSnack(l.settingsAsrProfileBaseUrlRequired);
      return;
    }
    final controller = context.read<RecorderController>();
    final profile = _profileFromForm(l);
    setState(() {
      _saving = true;
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
    });
    late final AsrProfileSaveResult result;
    try {
      final editingHasSecret = _profiles.any(
        (item) => item.id == profile.id && item.secretRef != null,
      );
      final noAuth = _profileEditMode &&
          _provider == AsrProviderIds.openAi &&
          _isAuthNone(_authMode);
      result = await controller.saveAsrProfile(
        profile: profile,
        secretFields: secret.isEmpty ? null : secret,
        clearSecret:
            secret.isEmpty &&
            (_clearKey || (noAuth && editingHasSecret)),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() {
      // Adopt the returned document even on error outcomes (for example
      // journalClearFailed/secretUnconfirmed): the runtime may already have
      // committed the profile document while reporting an error.
      _profiles = List<AsrProfile>.from(result.document.profiles);
      _activeProfileId = result.document.activeProfileId;
      _profilesBlocked = controller.asrProfilesBlocked;
      _profilesUnsupported = result.document.unsupportedSchema;
      _profilesCorrupt = result.document.corrupt;
      if (result.ok) {
        final next = result.profile ?? profile;
        _editingProfileId = next.id;
        _draftProfileId = null;
        _profileEditMode = true;
        _editorOpen = true;
        _provider = next.provider;
        _label.text = next.label;
        _baseUrl.text = next.baseUrl;
        _model.text = next.model;
        _language.text = next.language;
        _chunkSeconds.text = '${next.chunkSeconds}';
        _timeoutMs.text = '${next.timeoutMs}';
        _mode = next.provider == AsrProviderIds.inference
            ? AsrMode.batch
            : next.mode;
        _protocol = next.provider == AsrProviderIds.inference
            ? AsrApiProtocol.inference
            : AsrApiProtocol.openAi;
        _authMode =
            next.optionString('authMode') ??
            _defaultAuthModeFor(next.provider);
        _fileMode = next.optionString('fileMode') ?? 'auto';
        _fieldProfile =
            next.optionString('fieldProfile') ??
            (next.provider == AsrProviderIds.openAi ? 'openai' : '');
        _languageField =
            next.optionString(AsrOpenAiAdapter.languageFieldOption) ?? '';
        _resourceId.text =
            next.optionString('resourceId') ??
            (next.provider == AsrProviderIds.doubaoStream
                ? 'volc.seedasr.sauc.duration'
                : '');
        _apiKey.clear();
        _appId.clear();
        _apiSecret.clear();
        _accessToken.clear();
        _apiKeyError = null;
        _chunkError = null;
        _timeoutError = null;
        _clearKey = false;
        _apiKeyHasText = false;
        _apiKeyVisible = false;
        _testResult = null;
        _captureBaselines();
      }
    });
    _showSnack(result.message);
  }

  void _resetEditorAfterDelete() {
    _editingProfileId = null;
    _draftProfileId = null;
    // Stay on the Hub without falling back to the legacy single-config form.
    _profileEditMode = true;
    _editorOpen = false;
    _provider = AsrProviderIds.openAi;
    _label.clear();
    _baseUrl.clear();
    _model.clear();
    _language.clear();
    _chunkSeconds.text = '${AsrSettings.defaultChunkSeconds}';
    _timeoutMs.text = '${AsrSettings.defaultTimeoutMs}';
    _resourceId.clear();
    _authMode = _defaultAuthModeFor(_provider);
    _fileMode = 'auto';
    _fieldProfile = '';
    _languageField = '';
    _mode = AsrMode.auto;
    _protocol = AsrApiProtocol.openAi;
    _apiKey.clear();
    _appId.clear();
    _apiSecret.clear();
    _accessToken.clear();
    _apiKeyError = null;
    _chunkError = null;
    _timeoutError = null;
    _clearKey = false;
    _apiKeyHasText = false;
    _apiKeyVisible = false;
    _testResult = null;
    _extraOptionName.clear();
    _extraOptionValue.clear();
    _legacyOptions = <String, Object?>{};
    _captureBaselines();
  }

  Future<void> _retryBlockedTransaction() async {
    if (_saving || _probing || _testing) return;
    final controller = context.read<RecorderController>();
    setState(() => _saving = true);
    late final AsrProfileSaveResult result;
    try {
      result = await controller.retryPendingAsrProfileTransaction();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() {
      _profiles = List<AsrProfile>.from(result.document.profiles);
      _activeProfileId = result.document.activeProfileId;
      _profilesBlocked = controller.asrProfilesBlocked;
      _profilesUnsupported = result.document.unsupportedSchema;
      _profilesCorrupt = result.document.corrupt;
    });
    _showSnack(result.message);
  }

  Future<void> _discardBlockedTransaction() async {
    if (_saving || _probing || _testing) return;
    final controller = context.read<RecorderController>();
    setState(() => _saving = true);
    late final AsrProfileSaveResult result;
    try {
      result = await controller.discardPendingAsrProfileTransaction();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() {
      _profiles = List<AsrProfile>.from(result.document.profiles);
      _activeProfileId = result.document.activeProfileId;
      _profilesBlocked = controller.asrProfilesBlocked;
      _profilesUnsupported = result.document.unsupportedSchema;
      _profilesCorrupt = result.document.corrupt;
      if (_editingProfileId != null &&
          result.document.profileById(_editingProfileId!) == null) {
        _resetEditorAfterDelete();
      }
    });
    _showSnack(result.message);
  }

  Future<void> _deleteProfile(AsrProfile profile) async {
    if (_saving || _probing || _testing) return;
    final l = context.l10n;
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
    setState(() => _saving = true);
    late final AsrProfileSaveResult result;
    try {
      result = await controller.deleteAsrProfile(profile.id);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    setState(() {
      _profiles = List<AsrProfile>.from(result.document.profiles);
      _activeProfileId = result.document.activeProfileId;
      _profilesBlocked = controller.asrProfilesBlocked;
      _profilesUnsupported = result.document.unsupportedSchema;
      _profilesCorrupt = result.document.corrupt;
      final deletedFromDocument =
          result.document.profileById(profile.id) == null;
      if (deletedFromDocument &&
          (_editingProfileId == profile.id ||
              _draftProfileId == profile.id)) {
        _resetEditorAfterDelete();
      }
    });
    _showSnack(
      result.ok
          ? l.settingsAsrProfileDeleted
          : l.settingsAsrProfileDeleteFailed(result.message),
    );
  }

  Future<void> _testProfileRow(AsrProfile profile) async {
    if (_testing || _saving || _probing || _profilesBlocked) return;
    final controller = context.read<RecorderController>();
    setState(() => _testing = true);
    late final AsrTranscriptionTestResult result;
    try {
      result = await controller.testAsrProfile(profile, savedProfile: true);
    } finally {
      if (mounted) setState(() => _testing = false);
    }
    if (!mounted) return;
    setState(() {
      _profiles = List<AsrProfile>.from(controller.asrProfiles);
      _activeProfileId = controller.activeAsrProfileId;
      _profilesBlocked = controller.asrProfilesBlocked;
    });
    _showSnack(
      result.isSuccess
          ? context.l10n.settingsAsrProfileTestSuccess
          : result.message,
    );
  }

  Future<void> _testProfileForm() async {
    if (_testing || _saving || _probing || _profilesBlocked) return;
    final l = context.l10n;
    final validation = _validateChunkTimeout(l);
    if (validation != null) {
      _showSnack(l.asrSettingsNotTestedSnack(validation));
      return;
    }
    final secret = _secretBundleFromForm();
    if (!secret.isValid) {
      _showSnack(l.settingsAsrProfileInvalidSecret);
      return;
    }
    final rawUrl = _baseUrl.text.trim();
    if (rawUrl.isNotEmpty && normalizedAsrBaseUrl(rawUrl) == null) {
      _showSnack(l.asrErrorInvalidUrl);
      return;
    }
    final controller = context.read<RecorderController>();
    final profile = _profileFromForm(l);
    final saved = _profiles.any((item) => item.id == profile.id);
    setState(() {
      _testing = true;
      _testResult = null;
    });
    late final AsrTranscriptionTestResult result;
    try {
      result = await controller.testAsrProfile(
        profile,
        secretFields: secret.isEmpty ? null : secret,
        savedProfile: saved,
      );
    } finally {
      if (mounted) setState(() => _testing = false);
    }
    if (!mounted) return;
    setState(() {
      _testResult = result;
      if (result.isSuccess && saved) {
        _profiles = List<AsrProfile>.from(controller.asrProfiles);
        _activeProfileId = controller.activeAsrProfileId;
      }
    });
  }

  Widget _profileStatusBadge(
    AsrProfile profile,
    AppLocalizations l,
    RecorderController c,
  ) {
    final status = c.asrProfileCredentialStatusFor(profile.id);
    final String label;
    final Color color;
    if (status != AsrProfileCredentialStatus.complete) {
      label = l.settingsAsrStatusCredentialMissing;
      color = AppColors.warning;
    } else if (profile.hasVerifiedAt) {
      label = l.settingsAsrStatusVerified;
      color = AppColors.textSecondary;
    } else {
      label = l.settingsAsrStatusUnverified;
      color = AppColors.textSecondary;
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
    RecorderController c,
  ) {
    final selected = _activeProfileId == profile.id;
    final status = c.asrProfileCredentialStatusFor(profile.id);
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
            onPressed: (_saving || _probing || _testing)
                ? null
                : () => _selectAsrProfile(profile.id),
            icon: Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              size: 20,
              color: selected ? AppColors.accent : AppColors.textMuted,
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
                  profile.label,
                  style: AppType.rowTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                _profileStatusBadge(profile, l, c),
              ],
            ),
          ),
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
                  onPressed: _testing || _saving || _probing || _profilesBlocked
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
              onPressed: _testing || _saving || _probing || _profilesBlocked
                  ? null
                  : () => _testProfileRow(profile),
              icon: const Icon(Icons.graphic_eq, size: 18),
            ),
          IconButton(
            key: ValueKey('settings-asr-profile-edit-${profile.id}'),
            tooltip: l.settingsAsrProfileEditTooltip,
            onPressed: _saving || _probing || _testing
                ? null
                : () => _populateFromProfile(profile, editMode: true),
            icon: const Icon(Icons.edit_outlined, size: 18),
          ),
          IconButton(
            key: ValueKey('settings-asr-profile-delete-${profile.id}'),
            tooltip: l.settingsAsrProfileDeleteTooltip,
            onPressed: _saving || _probing || _testing
                ? null
                : () => _deleteProfile(profile),
            icon: const Icon(Icons.delete_outline, size: 18),
          ),
        ],
      ),
    );
  }

  // ── Local engine group helpers ─────────────────────────────────────

  AsrProfile? get _localEngineProfile {
    for (final profile in _profiles) {
      if (profile.id == AsrLocalEngineOptions.profileId) return profile;
    }
    return null;
  }

  String get _localModelId {
    final profile = _localEngineProfile;
    if (profile == null) return TranscriptionModelCatalog.defaultModelId;
    // Keep unknown catalog ids verbatim so the UI never marks a different
    // model as current; runtime resolution fails closed for unknown ids.
    return AsrLocalEngineProfile.modelIdOf(profile);
  }

  bool get _localEngineActive =>
      _activeProfileId == AsrLocalEngineOptions.profileId;

  /// True when the saved local profile names a model that is not part of the
  /// current catalog (for example a legacy single-file model id removed by
  /// the directory-model upgrade). The user must download a current model
  /// again.
  bool get _localModelNeedsUpgrade {
    final profile = _localEngineProfile;
    if (profile == null) return false;
    return TranscriptionModelCatalog.byId(
          AsrLocalEngineProfile.modelIdOf(profile),
        ) ==
        null;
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

  String? _validateLocalMirrorUrl(AppLocalizations l) {
    final raw = _localMirrorUrl.text.trim();
    if (raw.isEmpty) return null;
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

  Future<bool> _persistLocalEngineProfile({
    String? modelId,
    required bool activate,
  }) async {
    if (_saving || _probing || _testing) return false;
    final l = context.l10n;
    final idleError = _validateLocalIdleTimeout(l);
    final mirrorError = _validateLocalMirrorUrl(l);
    if (idleError != null || mirrorError != null) {
      setState(() {
        _localIdleError = idleError;
        _localMirrorError = mirrorError;
      });
      _showSnack(l.asrSettingsUnsavedSnack(idleError ?? mirrorError!));
      return false;
    }
    final controller = context.read<RecorderController>();
    final existing = _localEngineProfile;
    final chosenModelId = modelId ?? _localModelId;
    final idleSeconds = int.parse(_localIdleSeconds.text.trim());
    final mirror = _localMirrorUrl.text.trim();
    final contextText = _localContext.text.trim();
    final options = <String, Object?>{...?existing?.options};
    options.remove(AsrLocalEngineOptions.optionLocalEngineToken);
    options[AsrLocalEngineOptions.optionEngine] =
        AsrLocalEngineOptions.enginePcm2text;
    options[AsrLocalEngineOptions.optionModelId] = chosenModelId;
    options[AsrLocalEngineOptions.optionIdleTimeoutSeconds] = idleSeconds;
    if (mirror.isEmpty) {
      options.remove(AsrLocalEngineOptions.optionMirrorUrl);
    } else {
      options[AsrLocalEngineOptions.optionMirrorUrl] = mirror;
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
      _profiles = List<AsrProfile>.from(result.document.profiles);
      _activeProfileId = result.document.activeProfileId;
      _profilesBlocked = controller.asrProfilesBlocked;
      _profilesUnsupported = result.document.unsupportedSchema;
      _profilesCorrupt = result.document.corrupt;
      _localIdleSeconds.text = '$idleSeconds';
      _localMirrorUrl.text = mirror;
      _localContext.text = contextText;
      _localIdleError = null;
      _localMirrorError = null;
    });
    if (!result.ok) {
      _showSnack(result.message);
      return false;
    }
    final model = TranscriptionModelCatalog.byId(chosenModelId);
    _showSnack(
      activate
          ? l.settingsAsrLocalModelSelected(model?.displayName ?? chosenModelId)
          : l.settingsAsrLocalSettingsSaved,
    );
    return true;
  }

  Future<void> _saveLocalEngineSettings() async {
    await _persistLocalEngineProfile(activate: false);
  }

  Future<void> _downloadModel(TranscriptionModel model) async {
    final l = context.l10n;
    final mirror = _localMirrorUrl.text.trim();
    final mirrorError = _validateLocalMirrorUrl(l);
    if (mirrorError != null) {
      if (mounted) {
        setState(() {
          _localMirrorError = mirrorError;
          _localIdleError = null;
        });
        _showSnack(mirrorError);
      }
      return;
    }
    try {
      await _modelStore.download(
        model,
        mirrorUrl: mirror.isEmpty ? null : mirror,
      );
    } catch (_) {
      if (mounted) {
        _showSnack(l.settingsAsrLocalErrorGeneric);
      }
    }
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
    if (_localDeleteBusy.contains(model.id)) return;
    final inUse = _localModelId == model.id;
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
                style: const TextStyle(
                  color: AppColors.warning,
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
    setState(() => _localDeleteBusy.add(model.id));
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
      if (mounted) setState(() => _localDeleteBusy.remove(model.id));
    }
    if (!mounted) return;
    final after = _modelStore.stateFor(model.id);
    if (after.status == TranscriptionModelStatus.failed &&
        after.error == TranscriptionModelErrors.deleteFailed) {
      _showSnack(l.settingsAsrLocalErrorDelete);
      return;
    }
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

  Widget _localBadge(
    String label, {
    Key? key,
    Color? color,
    Color? fill,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.xxs,
      ),
      decoration: BoxDecoration(
        color: fill ?? AppColors.surfaceAlt,
        borderRadius: AppRadius.chipBorder,
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color ?? AppColors.textSecondary,
          fontSize: 11,
          height: 1.3,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Widget _buildLocalModelCard(
    TranscriptionModel model,
    TranscriptionModelState state,
    AppLocalizations l, {
    required bool profileBusy,
    required String savedMirror,
  }) {
    final isCurrent = _localModelId == model.id;
    final isActiveCurrent = isCurrent && _localEngineActive;
    final status = state.status;
    final activeTransfer =
        status == TranscriptionModelStatus.downloading ||
        status == TranscriptionModelStatus.verifying;
    final deleting = _localDeleteBusy.contains(model.id);
    final cancelling = _localCancelBusy.contains(model.id);
    final percent = _localModelPercent(model, state);
    final statusLabel = _localStatusLabel(model, state, l);
    final statusColor = switch (status) {
      TranscriptionModelStatus.ready => AppColors.success,
      TranscriptionModelStatus.failed => AppColors.danger,
      TranscriptionModelStatus.verifying => AppColors.warning,
      _ => AppColors.textSecondary,
    };
    final canDownload =
        !deleting &&
        (status == TranscriptionModelStatus.notDownloaded ||
            status == TranscriptionModelStatus.failed);
    final canResume = canDownload && state.downloadedBytes > 0;
    final showDownload = canDownload && !canResume;
    final mirror = savedMirror.trim();
    final tierLabel = _localModelTierLabel(model.tier, l);
    final primaryFile = _localModelPrimaryFile(model);
    final checksumPrefix = primaryFile.sha256;
    final checksumTooltip = model.files
        .map((file) => '${file.path}  ${file.sha256}')
        .join('\n');
    return Container(
      key: ValueKey('settings-asr-local-model-${model.id}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.xxs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                model.displayName,
                key: ValueKey('settings-asr-local-name-${model.id}'),
                style: AppType.rowTitle,
              ),
              if (tierLabel != null)
                _localBadge(
                  tierLabel,
                  key: ValueKey('settings-asr-local-tier-${model.id}'),
                ),
              if (model.recommended)
                _localBadge(
                  l.settingsAsrLocalRecommendedBadge,
                  key: ValueKey(
                    'settings-asr-local-recommended-${model.id}',
                  ),
                  color: AppColors.accent,
                  fill: AppColors.accentSoft,
                ),
              if (isActiveCurrent)
                _localBadge(
                  l.settingsAsrLocalCurrentBadge,
                  key: ValueKey('settings-asr-local-current-${model.id}'),
                  color: AppColors.accent,
                  fill: AppColors.accentSoft,
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.xxs),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xxs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                l.settingsAsrLocalQuantSizeLine(
                  model.quant,
                  _formatTranscriptionModelSize(model.bytes),
                ),
                key: ValueKey('settings-asr-local-size-${model.id}'),
                style: _localModelMetaStyle,
              ),
              Text(
                l.settingsAsrLocalLicenseLine(model.license),
                key: ValueKey('settings-asr-local-license-${model.id}'),
                style: _localModelMetaStyle,
              ),
              Text(
                l.settingsAsrLocalMemoryLine(model.minRamMb),
                key: ValueKey('settings-asr-local-memory-${model.id}'),
                style: _localModelMetaStyle,
              ),
              if (primaryFile.sha256 != null && checksumPrefix!.isNotEmpty)
                Tooltip(
                  message: checksumTooltip,
                  child: Text(
                    l.settingsAsrLocalChecksumLine(
                      checksumPrefix.length > 12
                          ? checksumPrefix.substring(0, 12)
                          : checksumPrefix,
                    ),
                    key: ValueKey('settings-asr-local-checksum-${model.id}'),
                    style: _localModelMetaStyle,
                  ),
                ),
              Text(
                l.settingsAsrLocalFilesLine(model.files.length),
                key: ValueKey('settings-asr-local-files-${model.id}'),
                style: _localModelMetaStyle,
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.xxs),
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xxs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Tooltip(
                message: _localModelSourceTooltip(model),
                child: Text(
                  l.settingsAsrLocalSourceLine(
                    _primaryTranscriptionSourceLabel(model),
                  ),
                  key: ValueKey('settings-asr-local-source-${model.id}'),
                  style: _localModelMetaStyle,
                ),
              ),
              if (mirror.isNotEmpty)
                Tooltip(
                  message: mirror,
                  child: Text(
                    l.settingsAsrLocalMirrorLine(mirror),
                    key: ValueKey('settings-asr-local-mirror-${model.id}'),
                    style: _localModelMetaStyle,
                  ),
                ),
              if (primaryFile.path != null)
                Text(
                  primaryFile.path!,
                  key: ValueKey('settings-asr-local-file-${model.id}'),
                  style: _localModelMetaStyle,
                ),
            ],
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            statusLabel,
            key: ValueKey('settings-asr-local-status-${model.id}'),
            style: TextStyle(
              color: statusColor,
              fontSize: 12,
              height: 1.3,
              fontWeight: FontWeight.w600,
            ),
          ),
          if (status == TranscriptionModelStatus.downloading) ...[
            const SizedBox(height: AppSpacing.xxs),
            Semantics(
              label: l.settingsAsrLocalStatusDownloading(percent),
              child: LinearProgressIndicator(
                key: ValueKey('settings-asr-local-progress-${model.id}'),
                value: state.totalBytes > 0
                    ? (state.downloadedBytes / state.totalBytes)
                          .clamp(0.0, 1.0)
                          .toDouble()
                    : null,
                minHeight: 4,
              ),
            ),
          ],
          if (status == TranscriptionModelStatus.failed) ...[
            const SizedBox(height: AppSpacing.xxs),
            Text(
              _localModelErrorText(state.error, l),
              key: ValueKey('settings-asr-local-error-${model.id}'),
              style: const TextStyle(
                color: AppColors.danger,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.xs),
          Wrap(
            spacing: AppSpacing.xs,
            runSpacing: AppSpacing.xxs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (showDownload)
                OutlinedButton(
                  key: ValueKey('settings-asr-local-download-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: deleting ? null : () => _downloadModel(model),
                  child: Text(l.settingsAsrLocalActionDownload),
                ),
              if (canResume)
                OutlinedButton(
                  key: ValueKey('settings-asr-local-resume-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: deleting ? null : () => _downloadModel(model),
                  child: Text(l.settingsAsrLocalActionResume),
                ),
              if (activeTransfer)
                TextButton(
                  key: ValueKey('settings-asr-local-cancel-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: cancelling ? null : () => _cancelModel(model),
                  child: Text(l.commonCancel),
                ),
              if (!activeTransfer && !deleting)
                TextButton(
                  key: ValueKey('settings-asr-local-delete-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: () => _confirmDeleteModel(model, l),
                  child: Text(l.settingsAsrLocalActionDelete),
                ),
              TextButton(
                key: ValueKey('settings-asr-local-select-${model.id}'),
                style: _localModelActionStyle,
                onPressed: (profileBusy || deleting || isActiveCurrent)
                    ? null
                    : () => _persistLocalEngineProfile(
                        modelId: model.id,
                        activate: true,
                      ),
                child: Text(
                  isActiveCurrent
                      ? l.settingsAsrLocalCurrentBadge
                      : l.settingsAsrLocalActionSetActive,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLocalEngineSettings(
    AppLocalizations l, {
    required bool profileBusy,
  }) {
    final selectedModel = TranscriptionModelCatalog.byId(_localModelId);
    final supportsContext = selectedModel?.supportsContext ?? false;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Column(
        key: const ValueKey('settings-asr-local-settings'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.settingsAsrLocalSettingsTitle, style: AppType.rowTitle),
          const SizedBox(height: AppSpacing.xs),
          _AsrField(
            key: const ValueKey('settings-asr-local-mirror-url'),
            controller: _localMirrorUrl,
            label: l.settingsAsrLocalMirrorLabel,
            hint: l.settingsAsrLocalMirrorHint,
            errorText: _localMirrorError,
            onChanged: (_) {
              if (_localMirrorError != null) {
                setState(() => _localMirrorError = null);
              } else {
                setState(() {});
              }
            },
          ),
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.settingsAsrLocalMirrorHelp,
            style: const TextStyle(
              color: AppColors.textMuted,
              fontSize: 11,
              height: 1.3,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          _AsrField(
            key: const ValueKey('settings-asr-local-idle-seconds'),
            controller: _localIdleSeconds,
            label: l.settingsAsrLocalIdleLabel,
            hint: l.asrSettingsDefaultHint(
              AsrLocalEngineOptions.defaultIdleTimeoutSeconds,
            ),
            keyboardType: TextInputType.number,
            errorText: _localIdleError,
            onChanged: (_) {
              if (_localIdleError != null) {
                setState(() => _localIdleError = null);
              } else {
                setState(() {});
              }
            },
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
              style: const TextStyle(
                color: AppColors.textMuted,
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
              onPressed: (profileBusy || _saving)
                  ? null
                  : _saveLocalEngineSettings,
              child: Text(l.settingsAsrLocalSaveSettings),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLocalEngineGroup(
    AppLocalizations l, {
    required bool profileBusy,
  }) {
    final savedMirror =
        _localEngineProfile
            ?.optionString(AsrLocalEngineOptions.optionMirrorUrl)
            ?.trim() ??
        '';
    return Column(
      key: const ValueKey('settings-asr-local-group'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Text(
            l.settingsAsrLocalPrivacyNote,
            key: const ValueKey('settings-asr-local-privacy-note'),
            style: const TextStyle(
              color: AppColors.textMuted,
              fontSize: 11,
              height: 1.3,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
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
                  style: const TextStyle(
                    color: AppColors.textSecondary,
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
        ListenableBuilder(
          listenable: _modelStore,
          builder: (context, _) {
            final states = <String, TranscriptionModelState>{
              for (final model in TranscriptionModelCatalog.models)
                model.id: _modelStore.stateOf(model),
            };
            final anyReady = states.values.any(
              (state) => state.status == TranscriptionModelStatus.ready,
            );
            final anyActive = states.values.any(
              (state) =>
                  state.status == TranscriptionModelStatus.downloading ||
                  state.status == TranscriptionModelStatus.verifying,
            );
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_localModelNeedsUpgrade)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(
                      l.settingsAsrLocalModelUpgraded,
                      key: const ValueKey('settings-asr-local-model-upgraded'),
                      style: const TextStyle(
                        color: AppColors.warning,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                if (!anyReady && !anyActive)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(
                      l.settingsAsrLocalEmptyHint,
                      key: const ValueKey('settings-asr-local-empty'),
                      style: const TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                for (final model in TranscriptionModelCatalog.models)
                  _buildLocalModelCard(
                    model,
                    states[model.id]!,
                    l,
                    profileBusy: profileBusy,
                    savedMirror: savedMirror,
                  ),
                _buildLocalEngineSettings(l, profileBusy: profileBusy),
              ],
            );
          },
        ),
      ],
    );
  }

  Widget _buildHub(AppLocalizations l, RecorderController c) {
    final cloud = _profiles.where((p) => !_isLocalProfile(p)).toList();
    // The built-in local engine profile is managed by the local engine group
    // instead of a generic row; user-created local profiles stay editable.
    final local = _profiles
        .where(
          (p) =>
              _isLocalProfile(p) &&
              p.id != AsrLocalEngineOptions.profileId,
        )
        .toList();
    return Column(
      key: const ValueKey('settings-asr-hub'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l.settingsAsrHubTitle,
          style: const TextStyle(
            color: AppColors.textPrimary,
            fontSize: 13,
            fontWeight: FontWeight.w600,
            height: 1.3,
          ),
        ),
        if (_profilesUnsupported)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              l.settingsAsrProfileUnsupportedSchema,
              key: const ValueKey('settings-asr-profiles-unsupported'),
              style: const TextStyle(
                color: AppColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
        if (_profilesCorrupt)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              l.settingsAsrProfileCorrupt,
              key: const ValueKey('settings-asr-profiles-corrupt'),
              style: const TextStyle(
                color: AppColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
        if (_profilesBlocked)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l.settingsAsrProfileBlocked,
                  key: const ValueKey('settings-asr-profiles-blocked'),
                  style: const TextStyle(
                    color: AppColors.warning,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
                Wrap(
                  spacing: AppSpacing.xs,
                  runSpacing: AppSpacing.xs,
                  children: [
                    OutlinedButton(
                      key: const ValueKey(
                        'settings-asr-profiles-blocked-retry',
                      ),
                      onPressed: _saving || _probing || _testing
                          ? null
                          : _retryBlockedTransaction,
                      child: Text(l.settingsAsrProfileBlockedRetry),
                    ),
                    TextButton(
                      key: const ValueKey(
                        'settings-asr-profiles-blocked-discard',
                      ),
                      style: _rowActionStyle,
                      onPressed: _saving || _probing || _testing
                          ? null
                          : _discardBlockedTransaction,
                      child: Text(l.settingsAsrProfileBlockedDiscard),
                    ),
                  ],
                ),
              ],
            ),
          ),
        const SizedBox(height: AppSpacing.xs),
        Container(
          key: const ValueKey('settings-asr-profile-list'),
          decoration: BoxDecoration(
            borderRadius: AppRadius.controlBorder,
            border: Border.all(color: AppColors.border),
          ),
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              InkWell(
                key: const ValueKey('settings-asr-profile-off'),
                canRequestFocus: false,
                onTap: (_saving || _probing || _testing)
                    ? null
                    : () => _selectAsrProfile(null),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(
                    children: [
                      IconButton(
                        key: const ValueKey('settings-asr-profile-select-off'),
                        tooltip: l.settingsAsrOptionOffSelectTooltip,
                        onPressed: (_saving || _probing || _testing)
                            ? null
                            : () => _selectAsrProfile(null),
                        icon: Icon(
                          _activeProfileId == null
                              ? Icons.radio_button_checked
                              : Icons.radio_button_off,
                          size: 20,
                          color: _activeProfileId == null
                              ? AppColors.accent
                              : AppColors.textMuted,
                        ),
                        constraints: const BoxConstraints.tightFor(
                          width: AppLayout.controlMd,
                          height: AppLayout.controlMd,
                        ),
                        padding: EdgeInsets.zero,
                      ),
                      const SizedBox(width: AppSpacing.xs),
                      Expanded(
                        child: Text(
                          l.settingsAsrOptionOff,
                          style: AppType.rowTitle,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs, bottom: 2),
                child: Text(
                  l.settingsAsrGroupCloud,
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
              if (cloud.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                  child: Text(
                    l.settingsAsrNoProfiles,
                    key: const ValueKey('settings-asr-no-profiles'),
                    style: AppType.secondary,
                  ),
                )
              else
                for (final profile in cloud) _profileRow(profile, l, c),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs, bottom: 2),
                child: Text(
                  l.settingsAsrGroupLocal,
                  key: const ValueKey('settings-asr-group-local'),
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    height: 1.3,
                  ),
                ),
              ),
              for (final profile in local) _profileRow(profile, l, c),
              _buildLocalEngineGroup(
                l,
                profileBusy: _saving || _probing || _testing,
              ),
            ],
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Align(
              alignment: Alignment.centerLeft,
              child: OutlinedButton.icon(
                key: const ValueKey('settings-asr-add'),
                style: const ButtonStyle(
                  minimumSize: WidgetStatePropertyAll(
                    Size(0, AppLayout.controlMd),
                  ),
                ),
                onPressed: _saving || _probing || _testing
                    ? null
                    : _showAddServicePicker,
                icon: const Icon(Icons.add, size: 16),
                label: Text(l.settingsAsrAddProfile),
              ),
            ),
          ],
        ),
      ],
    );
  }

  AsrProviderCatalogEntry? _catalogEntryForPrivacy(String providerId) {
    final rawUrl = normalizedAsrBaseUrl(_baseUrl.text.trim());
    for (final item in transcriptionProviderCatalog) {
      if (item.providerId != providerId || item.privacyUrl == null) continue;
      if (rawUrl != null &&
          item.baseUrl.isNotEmpty &&
          normalizedAsrBaseUrl(item.baseUrl) == rawUrl) {
        return item;
      }
    }
    for (final item in transcriptionProviderCatalog) {
      if (item.providerId == providerId && item.privacyUrl != null) {
        return item;
      }
    }
    return null;
  }

  Future<void> _openPrivacyUrl(String url) async {
    try {
      await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (_) {
      // Opening the browser is best effort; the URL stays selectable.
    }
  }

  Widget _buildPrivacyCard(AppLocalizations l) {
    if (!_isCloudProvider(_provider)) return const SizedBox.shrink();
    final host = _privacyHostForForm(_provider);
    final providerLabel = _providerLabel(_provider, l);
    final entry = _catalogEntryForPrivacy(_provider);
    return Container(
      key: const ValueKey('settings-asr-privacy'),
      margin: const EdgeInsets.only(top: AppSpacing.sm),
      padding: const EdgeInsets.all(AppSpacing.sm),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.controlBorder,
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l.settingsAsrPrivacyTitle,
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              height: 1.3,
            ),
          ),
          const SizedBox(height: AppSpacing.xxs),
          Text(l.settingsAsrPrivacyBody(host), style: AppType.secondary),
          const SizedBox(height: AppSpacing.xxs),
          Text(l.settingsAsrPrivacyAudio, style: AppType.secondary),
          const SizedBox(height: AppSpacing.xxs),
          Text(l.settingsAsrPrivacyWhen, style: AppType.secondary),
          const SizedBox(height: AppSpacing.xxs),
          Text(l.settingsAsrPrivacyCredentials, style: AppType.secondary),
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.settingsAsrPrivacyRetention(providerLabel),
            style: AppType.secondary,
          ),
          if (entry?.privacyUrl != null) ...[
            const SizedBox(height: AppSpacing.xxs),
            TextButton(
              key: const ValueKey('settings-asr-privacy-link'),
              onPressed: () => _openPrivacyUrl(entry.privacyUrl!),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: Size.zero,
                alignment: Alignment.centerLeft,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l.settingsAsrPrivacyPolicyLink,
                    style: const TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 11,
                      height: 1.3,
                    ),
                  ),
                  Text(
                    entry!.privacyUrl!,
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 11,
                      height: 1.3,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildOptionDropdown({
    required String optionKey,
    required String label,
    required String value,
    required List<(String, String)> options,
    required bool enabled,
  }) {
    return InputDecorator(
      decoration: InputDecoration(
        isDense: true,
        labelText: label,
        border: const OutlineInputBorder(borderRadius: AppRadius.controlBorder),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: ValueKey('settings-asr-option-$optionKey'),
          value: options.any((item) => item.$1 == value) ? value : null,
          isExpanded: true,
          isDense: true,
          items: [
            for (final option in options)
              DropdownMenuItem<String>(
                value: option.$1,
                child: Text(option.$2, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: enabled
              ? (next) {
                  if (next == null) return;
                  setState(() {
                    _setOptionValue(optionKey, next);
                    _testResult = null;
                  });
                }
              : null,
        ),
      ),
    );
  }

  void _setOptionValue(String optionKey, String value) {
    switch (optionKey) {
      case 'authMode':
        _authMode = value;
        final allowed = _visibleSecretFields();
        if (!allowed.contains(AsrSecretFields.apiKey)) {
          _apiKey.clear();
          _apiKeyHasText = false;
        }
        if (!allowed.contains(AsrSecretFields.appId)) _appId.clear();
        if (!allowed.contains(AsrSecretFields.apiSecret)) _apiSecret.clear();
        if (!allowed.contains(AsrSecretFields.accessToken)) {
          _accessToken.clear();
        }
      case 'fileMode':
        _fileMode = value;
      case 'fieldProfile':
        _fieldProfile = value;
      default:
        _resourceId.text = value;
    }
  }

  Widget _buildProviderAndSecretEditor(AppLocalizations l) {
    final adapter = _adapterFor(_provider);
    final providerIds = <String>[
      for (final entry in transcriptionProviderCatalog) entry.providerId,
    ];
    final uniqueProviders = <String>[];
    for (final id in providerIds) {
      if (!uniqueProviders.contains(id)) uniqueProviders.add(id);
    }
    final fields = _visibleSecretFields();
    final editingExisting =
        _editingProfileId != null &&
        _profiles.any((p) => p.id == _editingProfileId);
    final keyHint = _profileEditMode
        ? editingExisting
              ? l.settingsAsrSecretStored
              : l.settingsAsrSecretHintNew
        : _keyHint(l);
    final secretHint = editingExisting
        ? l.settingsAsrSecretHint
        : l.settingsAsrSecretHintNew;
    final showSecretKey =
        !_profileEditMode || fields.contains(AsrSecretFields.apiKey);
    final hasStoredProfileSecret =
        _profileEditMode &&
        editingExisting &&
        _profiles.any((p) => p.id == _editingProfileId && p.secretRef != null);
    final showClear =
        (!_profileEditMode && _settings.apiKeyRef != null) ||
        hasStoredProfileSecret;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _AsrField(
          key: const ValueKey('settings-asr-label'),
          controller: _label,
          label: l.settingsAsrProfileLabel,
          hint: l.settingsAsrProfileLabelHint,
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: AppSpacing.sm),
        InputDecorator(
          decoration: InputDecoration(
            isDense: true,
            labelText: l.settingsAsrProviderLabel,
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
              key: const ValueKey('settings-asr-provider'),
              value: uniqueProviders.contains(_provider) ? _provider : null,
              isExpanded: true,
              isDense: true,
              items: [
                for (final id in uniqueProviders)
                  DropdownMenuItem<String>(
                    value: id,
                    child: Text(
                      _providerLabel(id, l),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (_saving || _probing || _testing)
                  ? null
                  : (next) {
                      if (next == null) return;
                      setState(() {
                        _setProviderDefaults(next, clearSecrets: true);
                        _testResult = null;
                      });
                    },
            ),
          ),
        ),
        if (_profileEditMode && _provider == AsrProviderIds.openAi) ...[
          const SizedBox(height: AppSpacing.xs),
          SwitchListTile(
            key: const ValueKey('settings-asr-option-authNone'),
            contentPadding: EdgeInsets.zero,
            dense: true,
            title: Text(l.settingsAsrOptionNoAuth),
            value: _isAuthNone(_authMode),
            onChanged: (_saving || _probing || _testing)
                ? null
                : (enabled) {
                    setState(() {
                      _authMode = enabled
                          ? AsrSecretSchema.authModeNone
                          : 'apiKey';
                      if (enabled) {
                        _apiKey.clear();
                        _apiKeyHasText = false;
                        _clearKey = false;
                      }
                      _testResult = null;
                    });
                  },
          ),
        ],
        if (showSecretKey) ...[
          const SizedBox(height: AppSpacing.sm),
          _AsrField(
            key: const ValueKey('settings-asr-api-key'),
            controller: _apiKey,
            label: l.settingsAsrSecretKey,
            hint: keyHint,
            obscureText: !_apiKeyVisible,
            errorText: _apiKeyError,
            onChanged: _onKeyInputChanged,
            suffixIcon: IconButton(
              key: const ValueKey('settings-asr-api-key-visibility'),
              tooltip: _apiKeyVisible
                  ? l.asrSettingsHideKeyTooltip
                  : l.asrSettingsShowKeyTooltip,
              onPressed: () {
                final next = !_apiKeyVisible;
                if (!next) FocusScope.of(context).unfocus();
                setState(() => _apiKeyVisible = next);
              },
              icon: Icon(
                _apiKeyVisible ? Icons.visibility_off : Icons.visibility,
              ),
              iconSize: 18,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(
                width: AppLayout.controlMd,
                height: AppLayout.controlMd,
              ),
            ),
          ),
        ],
        if (fields.contains(AsrSecretFields.appId)) ...[
          const SizedBox(height: AppSpacing.sm),
          _AsrField(
            key: const ValueKey('settings-asr-secret-app-id'),
            controller: _appId,
            label: l.settingsAsrSecretAppId,
            hint: secretHint,
            obscureText: true,
            onChanged: (_) => setState(() {}),
          ),
        ],
        if (fields.contains(AsrSecretFields.apiSecret)) ...[
          const SizedBox(height: AppSpacing.sm),
          _AsrField(
            key: const ValueKey('settings-asr-secret-api-secret'),
            controller: _apiSecret,
            label: l.settingsAsrSecretApiSecret,
            hint: secretHint,
            obscureText: true,
            onChanged: (_) => setState(() {}),
          ),
        ],
        if (fields.contains(AsrSecretFields.accessToken)) ...[
          const SizedBox(height: AppSpacing.sm),
          _AsrField(
            key: const ValueKey('settings-asr-secret-access-token'),
            controller: _accessToken,
            label: l.settingsAsrSecretAccessToken,
            hint: secretHint,
            obscureText: true,
            onChanged: (_) => setState(() {}),
          ),
        ],
        if (showClear && showSecretKey && !_apiKeyHasText) ...[
          if (!_clearKey)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('settings-asr-clear-key'),
                style: _rowActionStyle,
                onPressed: _saving
                    ? null
                    : () => setState(() => _clearKey = true),
                child: Text(l.asrSettingsClearSavedKey),
              ),
            )
          else
            Row(
              key: const ValueKey('settings-asr-clear-key-pending'),
              children: [
                Expanded(
                  child: Text(
                    l.asrSettingsClearKeyPending,
                    style: AppType.secondary,
                  ),
                ),
                TextButton(
                  key: const ValueKey('settings-asr-clear-key-cancel'),
                  style: _rowActionStyle,
                  onPressed: _saving
                      ? null
                      : () => setState(() => _clearKey = false),
                  child: Text(l.commonCancel),
                ),
              ],
            ),
        ],
        if (_provider == AsrProviderIds.doubaoStream &&
            _optionSupported('authMode') &&
            (adapter?.secretSchema.modes.length ?? 0) > 1) ...[
          const SizedBox(height: AppSpacing.sm),
          _buildOptionDropdown(
            optionKey: 'authMode',
            label: l.settingsAsrOptionAuthMode,
            value: _authMode,
            options: [
              ('appKey', l.settingsAsrOptionAuthModeAppKey),
              ('apiKey', l.settingsAsrOptionAuthModeSingle),
            ],
            enabled: !(_saving || _probing || _testing),
          ),
        ],
        if (_optionSupported('resourceId')) ...[
          const SizedBox(height: AppSpacing.sm),
          _AsrField(
            key: const ValueKey('settings-asr-option-resourceId'),
            controller: _resourceId,
            label: l.settingsAsrOptionResourceId,
            hint: 'volc.seedasr.sauc.duration',
            onChanged: (_) => setState(() {}),
          ),
        ],
        if (_optionSupported('fileMode')) ...[
          const SizedBox(height: AppSpacing.sm),
          _buildOptionDropdown(
            optionKey: 'fileMode',
            label: l.settingsAsrOptionFileMode,
            value: _fileMode,
            options: [
              ('auto', l.settingsAsrOptionFileModeAuto),
              ('iat', l.settingsAsrOptionFileModeIat),
              ('lfasr', l.settingsAsrOptionFileModeLfasr),
            ],
            enabled: !(_saving || _probing || _testing),
          ),
        ],
        if (_optionSupported('fieldProfile')) ...[
          const SizedBox(height: AppSpacing.sm),
          _buildOptionDropdown(
            optionKey: 'fieldProfile',
            label: l.settingsAsrOptionFieldProfile,
            value: _fieldProfile,
            options: [
              ('openai', l.settingsAsrOptionFieldProfileOpenAi),
              ('minimal', l.settingsAsrOptionFieldProfileMinimal),
              ('together', l.settingsAsrOptionFieldProfileTogether),
              ('mistral', l.settingsAsrOptionFieldProfileMistral),
            ],
            enabled: !(_saving || _probing || _testing),
          ),
        ],
      ],
    );
  }

  /// Exact copy for the request-timeout validation, shared by 保存 and
  /// 发送测试音频 so the two paths cannot drift.
  static String? _timeoutValidationError(int? timeout, AppLocalizations l) {
    if (timeout == null ||
        timeout < AsrSettings.minTimeoutMs ||
        timeout > AsrSettings.maxTimeoutMs) {
      return l.asrSettingsTimeoutRangeError(
        AsrSettings.minTimeoutMs,
        AsrSettings.maxTimeoutMs,
        AsrSettings.defaultTimeoutMs,
      );
    }
    return null;
  }

  Future<void> _save() async {
    if (_saving || _probing || _testing) return;
    if (_profileEditMode) {
      await _saveProfile();
      return;
    }
    final l = context.l10n;
    // Validate before touching the key backend, the settings file or the
    // running session: an out-of-range value must never be silently clamped.
    final chunk = int.tryParse(_chunkSeconds.text.trim());
    final timeout = int.tryParse(_timeoutMs.text.trim());
    final chunkError =
        chunk == null ||
            chunk < AsrSettings.minChunkSeconds ||
            chunk > AsrSettings.maxChunkSeconds
        ? l.asrSettingsChunkRangeError(
            AsrSettings.minChunkSeconds,
            AsrSettings.maxChunkSeconds,
            AsrSettings.defaultChunkSeconds,
          )
        : null;
    final timeoutError = _timeoutValidationError(timeout, l);
    if (chunkError != null || timeoutError != null) {
      setState(() {
        _apiKeyError = null;
        _chunkError = chunkError;
        _timeoutError = timeoutError;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(
              l.asrSettingsUnsavedSnack(chunkError ?? timeoutError!),
            ),
          ),
        );
      return;
    }

    final controller = context.read<RecorderController>();
    final key = _apiKey.text.trim();
    if (key.isNotEmpty && !isAsrKeyHeaderSafe(key)) {
      final keyError = l.asrSecretInvalidKeyFormat;
      setState(() {
        _apiKeyError = keyError;
        _chunkError = null;
        _timeoutError = null;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(l.asrSettingsUnsavedSnack(keyError))),
        );
      return;
    }
    final candidate = _settings.copyWith(
      enabled: controller.asrEnabled,
      baseUrl: _baseUrl.text,
      model: _model.text,
      language: _language.text,
      mode: _protocol == AsrApiProtocol.inference ? AsrMode.batch : _mode,
      protocol: _protocol,
      chunkSeconds: chunk!,
      timeoutMs: timeout!,
    );
    setState(() {
      _saving = true;
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
    });
    controller.setPendingLegacyAsrProfileOptions(_legacyOptions);
    late final AsrSettingsApplyResult result;
    try {
      result = await controller.saveAsrSettings(
        candidate,
        apiKey: key.isEmpty ? null : key,
        clearKey: key.isEmpty && _clearKey,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    if (result.ok) {
      final savedMode = result.settings.protocol == AsrApiProtocol.inference
          ? AsrMode.batch
          : result.settings.mode;
      setState(() {
        _settings = result.settings;
        _baseUrl.text = result.settings.baseUrl;
        _model.text = result.settings.model;
        _language.text = result.settings.language;
        _chunkSeconds.text = '${result.settings.chunkSeconds}';
        _timeoutMs.text = '${result.settings.timeoutMs}';
        _mode = savedMode;
        _protocol = result.settings.protocol;
        _baselineUrl = result.settings.baseUrl;
        _baselineModel = result.settings.model;
        _baselineLanguage = result.settings.language;
        _baselineMode = savedMode;
        _baselineProtocol = result.settings.protocol;
        _baselineChunk = '${result.settings.chunkSeconds}';
        _baselineTimeout = '${result.settings.timeoutMs}';
        _apiKey.clear();
        _apiKeyHasText = false;
        _apiKeyError = null;
        _clearKey = false;
        // A result for the previous form values must not sit next to a newly
        // saved configuration.
        _testResult = null;
      });
    }
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(result.message)));
  }

  /// Explicit "check again" for a configured service. It only probes:
  /// never `setAsrEnabled(true)`, never `start()`, never a settings write.
  Future<void> _recheck() async {
    if (_probing || _saving || _testing) return;
    final controller = context.read<RecorderController>();
    setState(() => _probing = true);
    try {
      await controller.probeAsrEnvironment();
    } finally {
      if (mounted) setState(() => _probing = false);
    }
  }

  /// 「发送测试音频」: one real upload of the 1.5 s synthetic tone to the
  /// **current form values**.
  ///
  /// Deliberately not gated on the *saved* configuration: the point is to try
  /// a candidate service before saving it (do not add `if (!configured)`).
  /// Saving is not required and never happens here; the result panel is the
  /// only output. The live switch, health, PcmTap and the take protocol are
  /// untouched.
  Future<void> _testTranscription() async {
    if (_testing || _saving || _probing || _profilesBlocked) return;
    if (_profileEditMode) {
      await _testProfileForm();
      return;
    }
    final l = context.l10n;
    final rawTimeout = int.tryParse(_timeoutMs.text.trim());
    final timeoutError = _timeoutValidationError(rawTimeout, l);
    if (rawTimeout == null || timeoutError != null) {
      setState(() {
        _apiKeyError = null;
        _timeoutError = timeoutError;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(l.asrSettingsNotTestedSnack(timeoutError!))),
        );
      return;
    }
    final controller = context.read<RecorderController>();
    final key = _apiKey.text.trim();
    if (key.isNotEmpty && !isAsrKeyHeaderSafe(key)) {
      final keyError = l.asrSecretInvalidKeyFormat;
      setState(() {
        _apiKeyError = keyError;
        _timeoutError = null;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text(l.asrSettingsNotTestedSnack(keyError))),
        );
      return;
    }
    setState(() {
      _apiKeyError = null;
      _timeoutError = null;
      _testing = true;
      _testResult = null;
    });
    late final AsrTranscriptionTestResult result;
    try {
      final rawUrl = _baseUrl.text.trim();
      final sameAddress =
          normalizedAsrBaseUrl(rawUrl) ==
          normalizedAsrBaseUrl(_settings.baseUrl);
      final hasSavedKey = (_settings.apiKeyRef ?? '').isNotEmpty;
      final savedRef = sameAddress
          ? switch (_settings.apiKeyRef) {
              AsrSettings.apiKeyRefKeychain => AsrSecretRefs.legacyKeychain,
              AsrSettings.apiKeyRefFile => AsrSecretRefs.legacyFile,
              _ => null,
            }
          : null;
      final memorySaved =
          sameAddress && hasSavedKey && savedRef == null && _settings.apiKeyRef == AsrSettings.apiKeyRefMemory;
      if (key.isEmpty && hasSavedKey && !sameAddress) {
        result = AsrTranscriptionTestResult(
          kind: AsrTranscriptionTestKind.keyRequired,
          message: l.asrTestNewAddressNeedsKey,
        );
      } else if (key.isEmpty && memorySaved) {
        result = await controller.testAsrTranscription(
          baseUrl: _baseUrl.text,
          model: _model.text,
          language: _language.text,
          timeoutMs: rawTimeout,
          apiKey: null,
          protocol: _protocol,
        );
      } else {
        final provider = _protocol == AsrApiProtocol.inference
            ? AsrProviderIds.inference
            : AsrProviderIds.openAi;
        final options = <String, Object?>{..._legacyOptions};
        if (provider == AsrProviderIds.openAi) {
          if (key.isEmpty && savedRef == null) {
            options[AsrSecretSchema.authModeOption] =
                AsrSecretSchema.authModeNone;
          } else {
            options.remove(AsrSecretSchema.authModeOption);
          }
        }
        final profile = AsrProfile(
          id: AsrProfileStoreLimits.legacyProfileId,
          label: provider == AsrProviderIds.inference ? 'inference' : 'OpenAI',
          provider: provider,
          baseUrl: rawUrl,
          model: _model.text.trim(),
          language: _language.text.trim(),
          mode: provider == AsrProviderIds.inference ? AsrMode.batch : _mode,
          chunkSeconds:
              int.tryParse(_chunkSeconds.text.trim()) ??
              AsrSettings.defaultChunkSeconds,
          timeoutMs: rawTimeout,
          options: options,
          secretRef: savedRef,
        );
        result = await controller.testAsrProfile(
          profile,
          secretFields: key.isEmpty
              ? null
              : AsrSecretBundle(apiKey: key),
          savedProfile: false,
        );
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
    if (!mounted) return;
    setState(() => _testResult = result);
  }

  String _keyHint(AppLocalizations l) {
    return switch (_settings.apiKeyRef) {
      AsrSettings.apiKeyRefKeychain => l.asrSettingsKeyHintKeychain,
      AsrSettings.apiKeyRefFile => l.asrSettingsKeyHintFile,
      AsrSettings.apiKeyRefMemory => l.asrSettingsKeyHintMemory,
      _ => l.asrSettingsKeyHintNone,
    };
  }

  /// Typing a new key cancels a pending clear: the save path is
  /// `clearKey: key.isEmpty && _clearKey`, so a non-empty field overwrites the
  /// stored key and the 「保存后将清除」 statement would be wrong.
  void _onKeyInputChanged(String text) {
    final hasText = text.trim().isNotEmpty;
    if (hasText == _apiKeyHasText && !(hasText && _clearKey)) {
      if (_apiKeyError != null) {
        setState(() => _apiKeyError = null);
      } else {
        setState(() {});
      }
      return;
    }
    setState(() {
      _apiKeyHasText = hasText;
      if (hasText) _clearKey = false;
      _apiKeyError = null;
    });
  }

  Widget _fieldPair(Widget first, Widget second, {required bool stacked}) {
    if (stacked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          first,
          const SizedBox(height: AppSpacing.sm),
          second,
        ],
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final stack = constraints.maxWidth < (2 * 240 + AppSpacing.sm) * scale;
        if (stack) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              first,
              const SizedBox(height: AppSpacing.sm),
              second,
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: first),
            const SizedBox(width: AppSpacing.sm),
            Expanded(child: second),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final l = context.l10n;
    final stackedFields = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    return ValueListenableBuilder<AsrServiceHealth>(
      valueListenable: AsrService.instance.health,
      builder: (context, health, _) {
        return ValueListenableBuilder<String?>(
          valueListenable: AsrService.instance.healthDetail,
          builder: (context, detail, _) {
            // Availability follows the *saved* configuration; typing a URL
            // only takes effect after “保存服务配置”.
            final configured =
                _loaded &&
                (_settings.hasBaseUrl ||
                    c.asrConfigured ||
                    _isProfileConfigured(_activeProfileId));
            // Only a confirmed-usable service may be toggled: ready (running)
            // or stopped (configured but idle). failed/unavailable must grey
            // the switch out; unknown (not loaded/probed) and starting (probe
            // in flight) are not yet usable either. Recording is never gated.
            final available =
                configured &&
                !_probing &&
                (health == AsrServiceHealth.ready ||
                    health == AsrServiceHealth.stopped);
            // Explicit re-check is offered only for a configured service that
            // is not currently usable. It never enables the switch or starts
            // the client.
            final recheckable =
                configured &&
                !_saving &&
                !_probing &&
                !_testing &&
                (health == AsrServiceHealth.failed ||
                    health == AsrServiceHealth.unavailable ||
                    health == AsrServiceHealth.stopped);
            final showRecheck =
                configured &&
                !_saving &&
                (_probing ||
                    health == AsrServiceHealth.failed ||
                    health == AsrServiceHealth.unavailable ||
                    health == AsrServiceHealth.stopped);
            // A broken service is the row's main message, not a footnote:
            // colour the subtitle like the login-item / bridge status rows.
            final subtitleColor = !configured
                ? AppColors.textSecondary
                : switch (health) {
                    AsrServiceHealth.failed => AppColors.danger,
                    AsrServiceHealth.unavailable => AppColors.warning,
                    _ => AppColors.textSecondary,
                  };
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  title: l.asrSettingsSwitchTitle,
                  subtitle: _subtitle(
                    health,
                    detail,
                    configured: configured,
                    l: l,
                  ),
                  subtitleColor: subtitleColor,
                  // Show the real switch state. While failed/unavailable the
                  // switch cannot be turned on but an already-enabled feature
                  // can still be turned off (no dead zone).
                  value: c.asrEnabled,
                  onChanged: (c.asrEnabled || available)
                      ? (v) => c.setAsrEnabled(v)
                      : null,
                ),
                if (showRecheck) ...[
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      key: const ValueKey('settings-asr-recheck'),
                      style: _rowActionStyle,
                      onPressed: recheckable ? _recheck : null,
                      child: _probing
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: TickerMode(
                                    enabled: !MediaQuery.disableAnimationsOf(
                                      context,
                                    ),
                                    child: const CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(l.asrSettingsChecking),
                              ],
                            )
                          : Text(l.asrSettingsRecheckAction),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    l.asrSettingsRecheckHint,
                    key: const ValueKey('settings-asr-recheck-hint'),
                    style: const TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.sm),
                if (!configured && _loaded)
                  Text(
                    l.asrSettingsConfigureFirstHint,
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                if (_settings.apiKeyRef == AsrSettings.apiKeyRefFile)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(
                      l.asrSettingsKeyStorageFileNote,
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                if (_settings.apiKeyRef == AsrSettings.apiKeyRefMemory)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(
                      l.asrSettingsKeyStorageMemoryNote,
                      style: const TextStyle(
                        color: AppColors.warning,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                if (!_loaded)
                  Padding(
                    padding: const EdgeInsets.only(top: AppSpacing.sm),
                    child: Text(
                      l.asrSettingsLoadingConfig,
                      style: const TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                      ),
                    ),
                  )
                else ...[
                  const SizedBox(height: AppSpacing.sm),
                  _buildHub(l, c),
                  const SizedBox(height: AppSpacing.sm),
                  if (!_profileEditMode || _editorOpen) ...[
                    if (_profileEditMode) ...[
                      _buildProviderAndSecretEditor(l),
                      const SizedBox(height: AppSpacing.md),
                      _AsrField(
                        key: const ValueKey('settings-asr-base-url'),
                        controller: _baseUrl,
                        label: l.asrSettingsBaseUrlLabel,
                        hint: 'https://api.openai.com/v1',
                        onChanged: (_) => setState(() {}),
                      ),
                      _buildPrivacyCard(l),
                    ] else ...[
                      // 「快速预设」 sits directly above the form so it fills
                      // address/model/mode without changing the group's first row
                      // (the switch above owns the label→row rhythm).
                      Wrap(
                        spacing: AppSpacing.sm,
                        runSpacing: AppSpacing.sm,
                        children: [
                          for (final preset
                              in _showAddPicker
                                  ? const <AsrPreset>[]
                                  : asrPresets)
                            OutlinedButton(
                              key: ValueKey('settings-asr-preset-${preset.id}'),
                              style: const ButtonStyle(
                                minimumSize: WidgetStatePropertyAll(
                                  Size(0, AppLayout.controlMd),
                                ),
                                padding: WidgetStatePropertyAll(
                                  EdgeInsets.symmetric(
                                    horizontal: AppSpacing.sm,
                                  ),
                                ),
                              ),
                              onPressed: _saving || _probing || _testing
                                  ? null
                                  : () => _applyPreset(preset),
                              child: Text(_presetLabel(preset, l)),
                            ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        l.asrSettingsPresetHint,
                        style: const TextStyle(
                          color: AppColors.textMuted,
                          fontSize: 12,
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      _AsrField(
                        key: const ValueKey('settings-asr-base-url'),
                        controller: _baseUrl,
                        label: l.asrSettingsBaseUrlLabel,
                        hint: 'http://127.0.0.1:8390',
                        onChanged: (_) => setState(() {}),
                      ),
                      _buildPrivacyCard(l),
                      const SizedBox(height: AppSpacing.sm),
                      _AsrField(
                        key: const ValueKey('settings-asr-api-key'),
                        controller: _apiKey,
                        label: 'API Key',
                        hint: _keyHint(l),
                        obscureText: !_apiKeyVisible,
                        errorText: _apiKeyError,
                        onChanged: _onKeyInputChanged,
                        suffixIcon: IconButton(
                          key: const ValueKey(
                            'settings-asr-api-key-visibility',
                          ),
                          tooltip: _apiKeyVisible
                              ? l.asrSettingsHideKeyTooltip
                              : l.asrSettingsShowKeyTooltip,
                          onPressed: () {
                            final next = !_apiKeyVisible;
                            if (!next) FocusScope.of(context).unfocus();
                            setState(() => _apiKeyVisible = next);
                          },
                          icon: Icon(
                            _apiKeyVisible
                                ? Icons.visibility_off
                                : Icons.visibility,
                          ),
                          iconSize: 18,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: AppLayout.controlMd,
                            height: AppLayout.controlMd,
                          ),
                        ),
                      ),
                      // Reversible clear: marking swaps the button for a plain
                      // statement plus 「取消」, so the same area never shows two
                      // controls that claim to clear the key.
                      if (_settings.apiKeyRef != null && !_apiKeyHasText) ...[
                        if (!_clearKey)
                          Align(
                            alignment: Alignment.centerRight,
                            child: TextButton(
                              key: const ValueKey('settings-asr-clear-key'),
                              style: _rowActionStyle,
                              onPressed: _saving
                                  ? null
                                  : () => setState(() => _clearKey = true),
                              child: Text(l.asrSettingsClearSavedKey),
                            ),
                          )
                        else
                          Row(
                            key: const ValueKey(
                              'settings-asr-clear-key-pending',
                            ),
                            children: [
                              Expanded(
                                child: Text(
                                  l.asrSettingsClearKeyPending,
                                  style: AppType.secondary,
                                ),
                              ),
                              TextButton(
                                key: const ValueKey(
                                  'settings-asr-clear-key-cancel',
                                ),
                                style: _rowActionStyle,
                                onPressed: _saving
                                    ? null
                                    : () => setState(() => _clearKey = false),
                                child: Text(l.commonCancel),
                              ),
                            ],
                          ),
                      ],
                    ],
                    // Two stacked input rows need more than a hairline gap so
                    // the API Key field does not read as part of the 模型 row.
                    const SizedBox(height: AppSpacing.md),
                    if (_profileEditMode &&
                        _provider == AsrProviderIds.doubaoStream)
                      _AsrField(
                        key: const ValueKey('settings-asr-model'),
                        controller: _model,
                        label: l.asrSettingsModelLabel,
                        hint: l.asrSettingsModelHint,
                        onChanged: (_) => setState(() {}),
                      )
                    else
                      _fieldPair(
                        _AsrField(
                          key: const ValueKey('settings-asr-model'),
                          controller: _model,
                          label: l.asrSettingsModelLabel,
                          hint: l.asrSettingsModelHint,
                          onChanged: (_) => setState(() {}),
                        ),
                        _AsrField(
                          key: const ValueKey('settings-asr-language'),
                          controller: _language,
                          label: l.asrSettingsLanguageLabel,
                          hint: l.asrSettingsLanguageHint,
                          onChanged: (_) => setState(() {}),
                        ),
                        stacked: stackedFields,
                      ),
                    const SizedBox(height: AppSpacing.sm),
                    AdaptiveSegmented<AsrApiProtocol>(
                      controlKey: const ValueKey('settings-asr-protocol'),
                      segments: [
                        for (final protocol in AsrApiProtocol.values)
                          ButtonSegment(
                            value: protocol,
                            label: Text(protocol.label),
                          ),
                      ],
                      selected: {_protocol},
                      showSelectedIcon: false,
                      onSelectionChanged: _saving
                          ? null
                          : (selection) {
                              if (selection.isNotEmpty) {
                                _onProtocolChanged(selection.first);
                              }
                            },
                    ),
                    if (_protocol == AsrApiProtocol.inference) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        l.asrSettingsProtocolHint,
                        key: const ValueKey('settings-asr-protocol-hint'),
                        style: const TextStyle(
                          color: AppColors.textMuted,
                          fontSize: 12,
                          height: 1.3,
                        ),
                      ),
                    ],
                    const SizedBox(height: AppSpacing.sm),
                    AdaptiveSegmented<AsrMode>(
                      controlKey: const ValueKey('settings-asr-mode'),
                      segments: [
                        for (final mode in AsrMode.values)
                          ButtonSegment(value: mode, label: Text(mode.label)),
                      ],
                      selected: {
                        _protocol == AsrApiProtocol.inference
                            ? AsrMode.batch
                            : _mode,
                      },
                      showSelectedIcon: false,
                      onSelectionChanged:
                          (_saving || _protocol == AsrApiProtocol.inference)
                          ? null
                          : (selection) {
                              if (selection.isNotEmpty) {
                                setState(() => _mode = selection.first);
                              }
                            },
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    _fieldPair(
                      _AsrField(
                        key: const ValueKey('settings-asr-chunk-seconds'),
                        controller: _chunkSeconds,
                        label: l.asrSettingsChunkLabel,
                        hint: l.asrSettingsDefaultHint(
                          AsrSettings.defaultChunkSeconds,
                        ),
                        keyboardType: TextInputType.number,
                        errorText: _chunkError,
                        onChanged: (_) {
                          setState(() {
                            if (_chunkError != null) _chunkError = null;
                          });
                        },
                      ),
                      _AsrField(
                        key: const ValueKey('settings-asr-timeout-ms'),
                        controller: _timeoutMs,
                        label: l.asrSettingsTimeoutLabel,
                        hint: l.asrSettingsDefaultHint(
                          AsrSettings.defaultTimeoutMs,
                        ),
                        keyboardType: TextInputType.number,
                        errorText: _timeoutError,
                        onChanged: (_) {
                          setState(() {
                            if (_timeoutError != null) _timeoutError = null;
                          });
                        },
                      ),
                      stacked: stackedFields,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    if (_isDirty) ...[
                      Row(
                        key: const ValueKey('settings-asr-unsaved-hint'),
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Padding(
                            padding: EdgeInsets.only(top: 1),
                            child: Icon(
                              Icons.info_outline,
                              size: 14,
                              color: AppColors.warning,
                            ),
                          ),
                          const SizedBox(width: AppSpacing.xs),
                          Expanded(
                            child: Semantics(
                              liveRegion: true,
                              child: Text(
                                l.asrSettingsUnsavedChanges,
                                style: const TextStyle(
                                  color: AppColors.warning,
                                  fontSize: 12,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: AppSpacing.xs),
                    ],
                    // One row keeps the ASR section's added height near zero.
                    // Wrap (not Row) so a 520 pt window at 2× text can put the
                    // two actions on separate lines instead of overflowing.
                    Wrap(
                      alignment: WrapAlignment.end,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: AppSpacing.sm,
                      runSpacing: AppSpacing.sm,
                      children: [
                        TextButton(
                          key: const ValueKey('settings-asr-test'),
                          style: _rowActionStyle,
                          onPressed:
                              _testing ||
                                  _saving ||
                                  _probing ||
                                  _profilesBlocked
                              ? null
                              : _testTranscription,
                          child: _testing
                              ? Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      width: 16,
                                      height: 16,
                                      child: TickerMode(
                                        enabled:
                                            !MediaQuery.disableAnimationsOf(
                                              context,
                                            ),
                                        child: const CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    Text(l.asrSettingsTesting),
                                  ],
                                )
                              : Text(l.asrSettingsTestAction),
                        ),
                        FilledButton(
                          key: const ValueKey('settings-asr-save'),
                          onPressed: _saving || _probing || _testing
                              ? null
                              : _save,
                          child: _saving
                              ? SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: TickerMode(
                                    enabled: !MediaQuery.disableAnimationsOf(
                                      context,
                                    ),
                                    // The filled button's background is the accent
                                    // colour; the default indicator colour would
                                    // draw the same hue on top of itself.
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onPrimary,
                                    ),
                                  ),
                                )
                              : Text(l.asrSettingsSaveAction),
                        ),
                      ],
                    ),
                    const SizedBox(height: AppSpacing.xs),
                    Text(
                      l.asrSettingsBodyNote,
                      style: const TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                    if (_testResult != null) ...[
                      const SizedBox(height: AppSpacing.xs),
                      _AsrTestResultPanel(result: _testResult!),
                    ],
                  ],
                ],
              ],
            );
          },
        );
      },
    );
  }

  /// Preset button label: only the `local` preset carries localized copy;
  /// project-name presets keep [AsrPreset.label] in every language.
  static String _presetLabel(AsrPreset preset, AppLocalizations l) =>
      preset.id == 'local' ? l.presetLabelLocal : preset.label;

  static String _subtitle(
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
                style: const TextStyle(
                  color: AppColors.textPrimary,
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
              color: success ? AppColors.textSecondary : AppColors.warning,
              fontSize: 12,
              height: 1.3,
            ),
          ),
        if (success)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xxs),
            child: Text(
              context.l10n.asrSettingsTestResultHint,
              style: const TextStyle(
                color: AppColors.textMuted,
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
///
/// A single-line [TextField] prepends Flutter's newline-stripping formatter,
/// and native obscuring requires a single-line field. While the user edits a
/// concealed secret we therefore accept raw multiline input and mask the
/// rendered span here, so pasted newlines reach validation instead of being
/// silently removed; when unfocused the field returns to native obscuring.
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
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final bool obscureText;
  final TextInputType? keyboardType;
  final String? errorText;
  final ValueChanged<String>? onChanged;
  final Widget? suffixIcon;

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
