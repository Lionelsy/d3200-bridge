part of '../settings_screen.dart';

typedef _AsrProfileSaveCallback =
    Future<AsrProfileSaveResult> Function(
      AsrProfile profile, {
      AsrSecretBundle? secretFields,
      required bool clearSecret,
      required bool activate,
    });

typedef _AsrProfileTestCallback =
    Future<AsrTranscriptionTestResult> Function(
      AsrProfile profile, {
      AsrSecretBundle? secretFields,
      required bool savedProfile,
      required bool Function() stillCurrent,
    });

/// Modal add/edit dialog for one cloud or custom transcription profile.
///
/// The main form keeps only the fields a provider actually requires (name,
/// credentials, model or required address); optional endpoint, language,
/// timing and protocol/profile options live in the collapsible advanced
/// section. Test results stay inside the dialog next to the form.
class _AsrProfileEditorDialog extends StatefulWidget {
  const _AsrProfileEditorDialog({
    required this.initialProfile,
    required this.initialEntry,
    required this.draftId,
    required this.hasStoredSecret,
    required this.onSave,
    required this.onTest,
  });

  final AsrProfile? initialProfile;
  final AsrProviderCatalogEntry? initialEntry;
  final String draftId;
  final bool hasStoredSecret;
  final _AsrProfileSaveCallback onSave;
  final _AsrProfileTestCallback onTest;

  @override
  State<_AsrProfileEditorDialog> createState() =>
      _AsrProfileEditorDialogState();
}

class _AsrProfileEditorDialogState extends State<_AsrProfileEditorDialog> {
  final TextEditingController _label = TextEditingController();
  final _MaskableTextEditingController _apiKey =
      _MaskableTextEditingController();
  final _MaskableTextEditingController _appId =
      _MaskableTextEditingController();
  final _MaskableTextEditingController _apiSecret =
      _MaskableTextEditingController();
  final _MaskableTextEditingController _accessToken =
      _MaskableTextEditingController();
  final TextEditingController _baseUrl = TextEditingController();
  final TextEditingController _model = TextEditingController();
  final TextEditingController _language = TextEditingController();
  final TextEditingController _chunkSeconds = TextEditingController();
  final TextEditingController _timeoutMs = TextEditingController();
  final TextEditingController _resourceId = TextEditingController();

  String _provider = AsrProviderIds.openAi;
  AsrMode _mode = AsrMode.auto;
  AsrApiProtocol _protocol = AsrApiProtocol.openAi;
  String _authMode = 'apiKey';
  String _fileMode = 'auto';
  String _fieldProfile = 'openai';
  String _languageField = '';
  String _selectedPresetId = 'openai';
  String? _loadedPresetId;
  String? _loadedProvider;
  Map<String, Object?> _preservedOptions = <String, Object?>{};

  bool _apiKeyVisible = false;
  bool _clearKey = false;
  bool _apiKeyHasText = false;
  bool _testing = false;
  bool _saving = false;
  String? _apiKeyError;
  String? _chunkError;
  String? _timeoutError;
  AsrTranscriptionTestResult? _testResult;

  /// Monotonic edit counter: every configuration or credential mutation
  /// advances it and drops the shown result; a test response is only applied
  /// when the version recorded at tap time is still current. Never reset.
  int _editVersion = 0;

  bool get _isNew => widget.initialProfile == null;

  bool get _busy => _testing || _saving;

  /// Advances [_editVersion] and clears the shown test result; callers invoke
  /// this inside the same `setState` that applies the draft change.
  void _bumpEditVersion() {
    _editVersion++;
    _testResult = null;
  }

  bool get _vendorChanged =>
      widget.initialProfile != null &&
      _loadedPresetId != null &&
      _selectedPresetId != _loadedPresetId;

  bool get _providerChanged =>
      widget.initialProfile != null &&
      _loadedProvider != null &&
      _provider != _loadedProvider;

  bool get _credentialInvalidated => _vendorChanged || _providerChanged;

  bool get _hasStoredSecret =>
      widget.hasStoredSecret && !_credentialInvalidated;

  String get _profileId => widget.initialProfile?.id ?? widget.draftId;

  AsrProviderCatalogEntry get _currentEntry =>
      findAsrProviderPreset(_selectedPresetId) ??
      transcriptionProviderCatalog.first;

  @override
  void initState() {
    super.initState();
    final profile = widget.initialProfile;
    if (profile != null) {
      _loadProfile(profile);
    } else {
      final entry = widget.initialEntry ?? transcriptionProviderCatalog.first;
      _applyCatalogEntry(entry, AppL10n.current);
    }
  }

  @override
  void dispose() {
    _label.dispose();
    _apiKey.dispose();
    _appId.dispose();
    _apiSecret.dispose();
    _accessToken.dispose();
    _baseUrl.dispose();
    _model.dispose();
    _language.dispose();
    _chunkSeconds.dispose();
    _timeoutMs.dispose();
    _resourceId.dispose();
    super.dispose();
  }

  static String _defaultAuthModeFor(String providerId) {
    if (providerId == AsrProviderIds.doubaoStream) return 'appKey';
    if (providerId == AsrProviderIds.openAi) return 'apiKey';
    return 'default';
  }

  static bool _isAuthNone(String authMode) =>
      authMode == AsrSecretSchema.authModeNone;

  AsrProviderAdapter? _adapterFor(String providerId) =>
      AsrProviderRegistry.byId(providerId);

  void _loadProfile(AsrProfile profile) {
    _provider = profile.provider;
    _loadedProvider = profile.provider;
    _label.text = profile.label;
    _baseUrl.text = profile.baseUrl;
    _model.text = profile.model;
    _language.text = profile.language;
    _chunkSeconds.text = '${profile.chunkSeconds}';
    _timeoutMs.text = '${profile.timeoutMs}';
    _mode = profile.provider == AsrProviderIds.inference
        ? AsrMode.batch
        : profile.mode;
    _protocol = profile.provider == AsrProviderIds.inference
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
    _preservedOptions = <String, Object?>{...profile.options}
      ..remove(AsrLocalEngineOptions.optionLocalEngineToken);
    _selectedPresetId = _matchPresetId(profile);
    _loadedPresetId = _selectedPresetId;
    _clearFormTransient();
  }

  String _matchPresetId(AsrProfile profile) {
    final profileRoot = normalizedAsrBaseUrl(profile.baseUrl);
    for (final entry in transcriptionProviderCatalog) {
      if (entry.providerId != profile.provider) continue;
      if (entry.baseUrl.isEmpty) continue;
      if (profileRoot != null &&
          normalizedAsrBaseUrl(entry.baseUrl) == profileRoot) {
        return entry.id;
      }
    }
    if (profile.provider == AsrProviderIds.openAi) {
      return profileRoot == null ? 'openai' : 'custom';
    }
    for (final entry in transcriptionProviderCatalog) {
      if (entry.providerId == profile.provider) return entry.id;
    }
    return 'custom';
  }

  void _clearFormTransient() {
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
  }

  void _applyCatalogEntry(
    AsrProviderCatalogEntry entry,
    AppLocalizations l,
  ) {
    _selectedPresetId = entry.id;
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
        (entry.options[AsrOpenAiAdapter.languageFieldOption] as String?) ?? '';
    _preservedOptions = <String, Object?>{};
    _clearFormTransient();
  }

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

  bool get _addressRequired =>
      _provider == AsrProviderIds.inference ||
      _selectedPresetId == 'custom' ||
      _selectedPresetId == 'local';

  bool get _showModelInMain => _provider == AsrProviderIds.openAi;

  String _privacyHostForForm() {
    final raw = _baseUrl.text.trim();
    if (raw.isNotEmpty) {
      final uri = Uri.tryParse(raw);
      if (uri != null && uri.host.isNotEmpty) return uri.host;
    }
    return switch (_provider) {
      AsrProviderIds.openAi => 'api.openai.com',
      AsrProviderIds.doubaoStream => 'openspeech.bytedance.com',
      AsrProviderIds.xfyunIat => 'iat-api.xfyun.cn',
      AsrProviderIds.xfyunLfasr => 'raasr.xfyun.cn',
      AsrProviderIds.xfyunRtasr => 'rtasr.xfyun.cn',
      AsrProviderIds.inference => '127.0.0.1',
      _ => _provider,
    };
  }

  AsrProviderCatalogEntry? _catalogEntryForPrivacy() {
    final rawUrl = normalizedAsrBaseUrl(_baseUrl.text.trim());
    if (_provider == AsrProviderIds.openAi && rawUrl == null) {
      return findAsrProviderPreset('openai');
    }
    for (final item in transcriptionProviderCatalog) {
      if (item.providerId != _provider || item.privacyUrl == null) continue;
      if (rawUrl != null &&
          item.baseUrl.isNotEmpty &&
          normalizedAsrBaseUrl(item.baseUrl) == rawUrl) {
        return item;
      }
    }
    if (_provider != AsrProviderIds.openAi) {
      for (final item in transcriptionProviderCatalog) {
        if (item.providerId == _provider && item.privacyUrl != null) {
          return item;
        }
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

  void _showSnack(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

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

  AsrSecretBundle _secretBundleFromForm() {
    final raw = AsrSecretBundle(
      apiKey: _apiKey.text.trim(),
      appId: _appId.text.trim(),
      apiSecret: _apiSecret.text.trim(),
      accessToken: _accessToken.text.trim(),
    );
    return raw.filteredTo(_visibleSecretFields());
  }

  AsrProfile _profileFromForm(AppLocalizations l) {
    final id = _profileId;
    final options = <String, Object?>{..._preservedOptions};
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
    final invalidated = _credentialInvalidated;
    return AsrProfile(
      id: id,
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
      secretRef: invalidated ? null : widget.initialProfile?.secretRef,
      verifiedAt: invalidated ? null : widget.initialProfile?.verifiedAt,
    );
  }

  Future<void> _handleSave() async {
    if (_busy) return;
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
    final profile = _profileFromForm(l);
    final noAuth =
        _provider == AsrProviderIds.openAi && _isAuthNone(_authMode);
    final clearSecret =
        secret.isEmpty &&
        (_clearKey ||
            _credentialInvalidated ||
            (noAuth && _hasStoredSecret));
    setState(() {
      _saving = true;
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
    });
    late final AsrProfileSaveResult result;
    try {
      result = await widget.onSave(
        profile,
        secretFields: secret.isEmpty ? null : secret,
        clearSecret: clearSecret,
        activate: _isNew,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
    if (!mounted) return;
    if (result.ok) {
      Navigator.of(context).pop(result);
      return;
    }
    _showSnack(result.message);
  }

  Future<void> _handleTest() async {
    if (_busy) return;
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
    final profile = _profileFromForm(l);
    final requestVersion = _editVersion;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    late final AsrTranscriptionTestResult result;
    try {
      result = await widget.onTest(
        profile,
        secretFields: secret.isEmpty ? null : secret,
        savedProfile: !_isNew,
        stillCurrent: () => mounted && _editVersion == requestVersion,
      );
    } finally {
      if (mounted) setState(() => _testing = false);
    }
    if (!mounted || _editVersion != requestVersion) return;
    setState(() => _testResult = result);
  }

  void _onKeyInputChanged(String text) {
    final hasText = text.trim().isNotEmpty;
    setState(() {
      _bumpEditVersion();
      _apiKeyError = null;
      if (hasText != _apiKeyHasText || (hasText && _clearKey)) {
        _apiKeyHasText = hasText;
        if (hasText) _clearKey = false;
      }
    });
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
    }
  }

  String get _inferencePresetId {
    for (final entry in transcriptionProviderCatalog) {
      if (entry.providerId == AsrProviderIds.inference) return entry.id;
    }
    return 'custom';
  }

  void _onProtocolChanged(AsrApiProtocol protocol) {
    final inferencePresetId = _inferencePresetId;
    setState(() {
      _protocol = protocol;
      if (protocol == AsrApiProtocol.inference) {
        _mode = AsrMode.batch;
        _provider = AsrProviderIds.inference;
        _selectedPresetId = inferencePresetId;
        _fieldProfile = '';
        _languageField = '';
      } else if (_provider == AsrProviderIds.inference) {
        _provider = AsrProviderIds.openAi;
        if (_selectedPresetId == inferencePresetId) {
          _selectedPresetId = 'custom';
        }
        if (_fieldProfile.isEmpty) _fieldProfile = 'openai';
      }
      _bumpEditVersion();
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

  Widget _buildOptionDropdown({
    required String optionKey,
    required String label,
    required String value,
    required List<(String, String)> options,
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
          onChanged: _busy
              ? null
              : (next) {
                  if (next == null) return;
                  setState(() {
                    _setOptionValue(optionKey, next);
                    _bumpEditVersion();
                  });
                },
        ),
      ),
    );
  }

  Widget _buildVendorSelector(AppLocalizations l) {
    return InputDecorator(
      decoration: InputDecoration(
        isDense: true,
        labelText: l.settingsAsrProviderLabel,
        border: const OutlineInputBorder(borderRadius: AppRadius.controlBorder),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          key: const ValueKey('settings-asr-vendor'),
          value: transcriptionProviderCatalog.any(
            (entry) => entry.id == _selectedPresetId,
          )
              ? _selectedPresetId
              : null,
          isExpanded: true,
          isDense: true,
          items: [
            for (final entry in transcriptionProviderCatalog)
              DropdownMenuItem<String>(
                value: entry.id,
                child: Text(
                  _catalogEntryLabel(entry, l),
                  key: ValueKey('settings-asr-preset-${entry.id}'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
          onChanged: _busy
              ? null
              : (next) {
                  if (next == null || next == _selectedPresetId) return;
                  final entry = findAsrProviderPreset(next);
                  if (entry == null) return;
                  setState(() {
                    _applyCatalogEntry(entry, l);
                    _bumpEditVersion();
                  });
                },
        ),
      ),
    );
  }

  Widget _buildSecretFields(AppLocalizations l) {
    final fields = _visibleSecretFields();
    final keyHint = _hasStoredSecret
        ? l.settingsAsrSecretStored
        : l.settingsAsrSecretHintNew;
    final secretHint = _hasStoredSecret
        ? l.settingsAsrSecretHint
        : l.settingsAsrSecretHintNew;
    final showSecretKey = fields.contains(AsrSecretFields.apiKey);
    final showClear = _hasStoredSecret && showSecretKey;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showSecretKey) ...[
          _AsrField(
            key: const ValueKey('settings-asr-api-key'),
            controller: _apiKey,
            label: l.settingsAsrSecretKey,
            hint: keyHint,
            enabled: !_saving,
            obscureText: !_apiKeyVisible,
            errorText: _apiKeyError,
            onChanged: _onKeyInputChanged,
            suffixIcon: IconButton(
              key: const ValueKey('settings-asr-api-key-visibility'),
              tooltip: _apiKeyVisible
                  ? l.asrSettingsHideKeyTooltip
                  : l.asrSettingsShowKeyTooltip,
              onPressed: _saving
                  ? null
                  : () {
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
          const SizedBox(height: AppSpacing.sm),
        ],
        if (fields.contains(AsrSecretFields.appId)) ...[
          _AsrField(
            key: const ValueKey('settings-asr-secret-app-id'),
            controller: _appId,
            label: l.settingsAsrSecretAppId,
            hint: secretHint,
            enabled: !_saving,
            obscureText: true,
            onChanged: (_) => setState(() => _bumpEditVersion()),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (fields.contains(AsrSecretFields.apiSecret)) ...[
          _AsrField(
            key: const ValueKey('settings-asr-secret-api-secret'),
            controller: _apiSecret,
            label: l.settingsAsrSecretApiSecret,
            hint: secretHint,
            enabled: !_saving,
            obscureText: true,
            onChanged: (_) => setState(() => _bumpEditVersion()),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (fields.contains(AsrSecretFields.accessToken)) ...[
          _AsrField(
            key: const ValueKey('settings-asr-secret-access-token'),
            controller: _accessToken,
            label: l.settingsAsrSecretAccessToken,
            hint: secretHint,
            enabled: !_saving,
            obscureText: true,
            onChanged: (_) => setState(() => _bumpEditVersion()),
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
        if (showClear && !_apiKeyHasText) ...[
          if (!_clearKey)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                key: const ValueKey('settings-asr-clear-key'),
                style: _rowActionStyle,
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        _clearKey = true;
                        _bumpEditVersion();
                      }),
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
                    style: AppType.secondary.copyWith(color: context.appColors.textSecondary),
                  ),
                ),
                TextButton(
                  key: const ValueKey('settings-asr-clear-key-cancel'),
                  style: _rowActionStyle,
                  onPressed: _busy
                      ? null
                      : () => setState(() {
                          _clearKey = false;
                          _bumpEditVersion();
                        }),
                  child: Text(l.commonCancel),
                ),
              ],
            ),
          const SizedBox(height: AppSpacing.xs),
        ],
      ],
    );
  }

  Widget _buildBaseUrlField(AppLocalizations l) {
    final entry = _currentEntry;
    final hint = entry.baseUrl.isNotEmpty
        ? entry.baseUrl
        : (_provider == AsrProviderIds.inference
              ? 'http://127.0.0.1:8080'
              : 'https://api.openai.com');
    return _AsrField(
      key: const ValueKey('settings-asr-base-url'),
      controller: _baseUrl,
      label: l.asrSettingsBaseUrlLabel,
      hint: hint,
      enabled: !_saving,
      onChanged: (_) => setState(() => _bumpEditVersion()),
    );
  }

  Widget _buildModelField(AppLocalizations l) {
    return _AsrField(
      key: const ValueKey('settings-asr-model'),
      controller: _model,
      label: l.asrSettingsModelLabel,
      hint: l.asrSettingsModelHint,
      enabled: !_saving,
      onChanged: (_) => setState(() => _bumpEditVersion()),
    );
  }

  Widget _buildPrivacyRow(AppLocalizations l) {
    final host = _privacyHostForForm();
    final entry = _catalogEntryForPrivacy();
    final url = entry?.privacyUrl;
    return Padding(
      key: const ValueKey('settings-asr-privacy'),
      padding: const EdgeInsets.only(top: AppSpacing.xs),
      child: Wrap(
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: AppSpacing.xs,
        runSpacing: 0,
        children: [
          Text(
            l.settingsAsrPrivacyShort(host),
            style: TextStyle(
              color: context.appColors.textMuted,
              fontSize: 11,
              height: 1.3,
            ),
          ),
          if (url != null)
            TextButton(
              key: const ValueKey('settings-asr-privacy-link'),
              onPressed: () => _openPrivacyUrl(url),
              style: TextButton.styleFrom(
                padding: EdgeInsets.zero,
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: Text(
                l.settingsAsrPrivacyPolicyLink,
                style: TextStyle(
                  color: context.appColors.accent,
                  fontSize: 11,
                  height: 1.3,
                  decoration: TextDecoration.underline,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildAdvanced(AppLocalizations l) {
    final adapter = _adapterFor(_provider);
    final showProtocol =
        _provider == AsrProviderIds.openAi ||
        _provider == AsrProviderIds.inference;
    final stackedFields = MediaQuery.textScalerOf(context).scale(1) >= 1.3;
    return ExpansionTile(
      key: const ValueKey('settings-asr-advanced-toggle'),
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(top: AppSpacing.xs),
      minTileHeight: 36,
      maintainState: true,
      title: Text(
        l.settingsAsrAdvancedSettings,
        style: TextStyle(
          color: context.appColors.textSecondary,
          fontSize: 12,
          fontWeight: FontWeight.w600,
          height: 1.3,
        ),
      ),
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!_addressRequired) ...[
              _buildBaseUrlField(l),
              const SizedBox(height: AppSpacing.sm),
            ],
            _AsrField(
              key: const ValueKey('settings-asr-language'),
              controller: _language,
              label: l.asrSettingsLanguageLabel,
              hint: l.asrSettingsLanguageHint,
              enabled: !_saving,
              onChanged: (_) => setState(() => _bumpEditVersion()),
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
                enabled: !_saving,
                keyboardType: TextInputType.number,
                errorText: _chunkError,
                onChanged: (_) {
                  setState(() {
                    if (_chunkError != null) _chunkError = null;
                    _bumpEditVersion();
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
                enabled: !_saving,
                keyboardType: TextInputType.number,
                errorText: _timeoutError,
                onChanged: (_) {
                  setState(() {
                    if (_timeoutError != null) _timeoutError = null;
                    _bumpEditVersion();
                  });
                },
              ),
              stacked: stackedFields,
            ),
            if (showProtocol) ...[
              const SizedBox(height: AppSpacing.sm),
              AdaptiveSegmented<AsrApiProtocol>(
                controlKey: const ValueKey('settings-asr-protocol'),
                segments: [
                  for (final protocol in AsrApiProtocol.values)
                    ButtonSegment(value: protocol, label: Text(protocol.label)),
                ],
                selected: {_protocol},
                showSelectedIcon: false,
                onSelectionChanged: _busy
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
                  style: TextStyle(
                    color: context.appColors.textMuted,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],
            ],
            const SizedBox(height: AppSpacing.sm),
            AdaptiveSegmented<AsrMode>(
              controlKey: const ValueKey('settings-asr-mode'),
              segments: [
                for (final mode in AsrMode.values)
                  ButtonSegment(value: mode, label: Text(mode.label)),
              ],
              selected: {
                _protocol == AsrApiProtocol.inference ? AsrMode.batch : _mode,
              },
              showSelectedIcon: false,
              onSelectionChanged:
                  (_busy || _protocol == AsrApiProtocol.inference)
                  ? null
                  : (selection) {
                      if (selection.isNotEmpty) {
                        setState(() {
                          _mode = selection.first;
                          _bumpEditVersion();
                        });
                      }
                    },
            ),
            if (_provider == AsrProviderIds.openAi) ...[
              const SizedBox(height: AppSpacing.xs),
              SwitchListTile(
                key: const ValueKey('settings-asr-option-authNone'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(l.settingsAsrOptionNoAuth),
                value: _isAuthNone(_authMode),
                onChanged: _busy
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
                          _bumpEditVersion();
                        });
                      },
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
              ),
            ],
            if (_optionSupported('resourceId')) ...[
              const SizedBox(height: AppSpacing.sm),
              _AsrField(
                key: const ValueKey('settings-asr-option-resourceId'),
                controller: _resourceId,
                label: l.settingsAsrOptionResourceId,
                hint: 'volc.seedasr.sauc.duration',
                enabled: !_saving,
                onChanged: (_) => setState(() => _bumpEditVersion()),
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
              ),
            ],
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final screenHeight = MediaQuery.sizeOf(context).height;
    return Dialog(
      key: const ValueKey('settings-asr-profile-dialog'),
      insetPadding: const EdgeInsets.all(AppSpacing.lg),
      constraints: const BoxConstraints(minWidth: 280, maxWidth: 560),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 560,
          maxHeight: screenHeight * 0.86,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.sm,
                AppSpacing.sm,
                AppSpacing.sm,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      _isNew
                          ? l.settingsAsrAddProfile
                          : l.settingsAsrEditProfileTitle,
                      style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('settings-asr-dialog-close'),
                    tooltip: l.commonClose,
                    onPressed: _busy
                        ? null
                        : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  AppSpacing.md,
                  AppSpacing.lg,
                  AppSpacing.sm,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _AsrField(
                      key: const ValueKey('settings-asr-label'),
                      controller: _label,
                      label: l.settingsAsrProfileLabel,
                      hint: l.settingsAsrProfileLabelHint,
                      enabled: !_saving,
                      onChanged: (_) => setState(() => _bumpEditVersion()),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    _buildVendorSelector(l),
                    const SizedBox(height: AppSpacing.sm),
                    _buildSecretFields(l),
                    if (_addressRequired) ...[
                      _buildBaseUrlField(l),
                      const SizedBox(height: AppSpacing.sm),
                    ],
                    if (_showModelInMain) ...[
                      _buildModelField(l),
                      const SizedBox(height: AppSpacing.sm),
                    ],
                    _buildPrivacyRow(l),
                    const SizedBox(height: AppSpacing.xs),
                    _buildAdvanced(l),
                    if (_testResult != null) ...[
                      const SizedBox(height: AppSpacing.xs),
                      _AsrTestResultPanel(result: _testResult!),
                    ],
                  ],
                ),
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.sm,
              ),
              child: Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                children: [
                  TextButton(
                    key: const ValueKey('settings-asr-test'),
                    style: _rowActionStyle,
                    onPressed: _busy ? null : _handleTest,
                    child: _testing
                        ? Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 16,
                                height: 16,
                                child: TickerMode(
                                  enabled:
                                      !MediaQuery.disableAnimationsOf(context),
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
                    onPressed: _busy ? null : _handleSave,
                    child: _saving
                        ? SizedBox(
                            width: 16,
                            height: 16,
                            child: TickerMode(
                              enabled: !MediaQuery.disableAnimationsOf(context),
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Theme.of(context).colorScheme.onPrimary,
                              ),
                            ),
                          )
                        : Text(l.asrSettingsSaveAction),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
