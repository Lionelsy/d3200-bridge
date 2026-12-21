part of '../settings_screen.dart';

/// 「实时转写」：用户自建 ASR 服务（URL + API Key + 模型 + 语言）。
///
/// The App is a pure client: it never probes a local runtime and never spawns
/// a child process. An empty/invalid URL or unreachable service greys the
/// switch out (fail-closed) but never affects recording, the virtual microphone
/// or Typeless. Partial text stays on the recording view; it never enters
/// `statusMessage` or the 25-key menu-bar snapshot.
class _AsrSection extends StatefulWidget {
  const _AsrSection();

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

  bool get _isDirty {
    if (!_loaded) return false;
    return _baseUrl.text != _baselineUrl ||
        _model.text != _baselineModel ||
        _language.text != _baselineLanguage ||
        _mode != _baselineMode ||
        _protocol != _baselineProtocol ||
        _chunkSeconds.text.trim() != _baselineChunk ||
        _timeoutMs.text.trim() != _baselineTimeout ||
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
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _apiKey.dispose();
    _model.dispose();
    _language.dispose();
    _chunkSeconds.dispose();
    _timeoutMs.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final settings = await context.read<RecorderController>().loadAsrSettings();
    if (!mounted) return;
    final loadedMode = settings.protocol == AsrApiProtocol.inference
        ? AsrMode.batch
        : settings.mode;
    setState(() {
      _settings = settings;
      _baseUrl.text = settings.baseUrl;
      _model.text = settings.model;
      _language.text = settings.language;
      _chunkSeconds.text = '${settings.chunkSeconds}';
      _timeoutMs.text = '${settings.timeoutMs}';
      _mode = loadedMode;
      _protocol = settings.protocol;
      _baselineUrl = settings.baseUrl;
      _baselineModel = settings.model;
      _baselineLanguage = settings.language;
      _baselineMode = loadedMode;
      _baselineProtocol = settings.protocol;
      _baselineChunk = '${settings.chunkSeconds}';
      _baselineTimeout = '${settings.timeoutMs}';
      _apiKeyError = null;
      _chunkError = null;
      _timeoutError = null;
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
      _mode = preset.protocol == AsrApiProtocol.inference
          ? AsrMode.batch
          : preset.mode;
      final language = preset.language;
      if (language != null) _language.text = language;
      _testResult = null;
    });
  }

  /// Switching to the native `/inference` protocol locks the transport to
  /// batch; switching back to OpenAI-compatible re-enables the mode selector.
  void _onProtocolChanged(AsrApiProtocol protocol) {
    setState(() {
      _protocol = protocol;
      if (protocol == AsrApiProtocol.inference) _mode = AsrMode.batch;
      _testResult = null;
    });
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
    if (_testing || _saving || _probing) return;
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
          SnackBar(
            content: Text(l.asrSettingsNotTestedSnack(timeoutError!)),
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
      result = await controller.testAsrTranscription(
        baseUrl: _baseUrl.text,
        model: _model.text,
        language: _language.text,
        timeoutMs: rawTimeout,
        apiKey: key.isEmpty ? null : key,
        protocol: _protocol,
      );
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
        children: [first, const SizedBox(height: AppSpacing.sm), second],
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final stack =
            constraints.maxWidth < (2 * 240 + AppSpacing.sm) * scale;
        if (stack) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [first, const SizedBox(height: AppSpacing.sm), second],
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
            final configured = _loaded && _settings.hasBaseUrl;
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
                  // 「快速预设」 sits directly above the form so it fills
                  // address/model/mode without changing the group's first row
                  // (the switch above owns the label→row rhythm).
                  Wrap(
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.sm,
                    children: [
                      for (final preset in asrPresets)
                        OutlinedButton(
                          key: ValueKey('settings-asr-preset-${preset.id}'),
                          style: const ButtonStyle(
                            minimumSize: WidgetStatePropertyAll(
                              Size(0, AppLayout.controlMd),
                            ),
                            padding: WidgetStatePropertyAll(
                              EdgeInsets.symmetric(horizontal: AppSpacing.sm),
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
                        key: const ValueKey('settings-asr-clear-key-pending'),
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
                  // Two stacked input rows need more than a hairline gap so
                  // the API Key field does not read as part of the 模型 row.
                  const SizedBox(height: AppSpacing.md),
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
                        onPressed: _testing || _saving || _probing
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
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.onPrimary,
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
    return TextSpan(
      style: style,
      text: '•' * value.text.length,
    );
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
        border: const OutlineInputBorder(
          borderRadius: AppRadius.controlBorder,
        ),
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
