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
  static String? _timeoutValidationError(int? timeout) {
    if (timeout == null ||
        timeout < AsrSettings.minTimeoutMs ||
        timeout > AsrSettings.maxTimeoutMs) {
      return '请求超时需为 ${AsrSettings.minTimeoutMs}–${AsrSettings.maxTimeoutMs} 毫秒'
          '（即 1–120 秒，默认 ${AsrSettings.defaultTimeoutMs}）';
    }
    return null;
  }

  Future<void> _save() async {
    if (_saving || _probing || _testing) return;
    // Validate before touching the key backend, the settings file or the
    // running session: an out-of-range value must never be silently clamped.
    final chunk = int.tryParse(_chunkSeconds.text.trim());
    final timeout = int.tryParse(_timeoutMs.text.trim());
    final chunkError =
        chunk == null ||
            chunk < AsrSettings.minChunkSeconds ||
            chunk > AsrSettings.maxChunkSeconds
        ? '批量分块需为 ${AsrSettings.minChunkSeconds}–${AsrSettings.maxChunkSeconds} '
              '的整数秒（默认 ${AsrSettings.defaultChunkSeconds}）'
        : null;
    final timeoutError = _timeoutValidationError(timeout);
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
          SnackBar(content: Text('未保存：${chunkError ?? timeoutError}')),
        );
      return;
    }

    final controller = context.read<RecorderController>();
    final key = _apiKey.text.trim();
    if (key.isNotEmpty && !isAsrKeyHeaderSafe(key)) {
      const keyError = asrInvalidKeyMessage;
      setState(() {
        _apiKeyError = keyError;
        _chunkError = null;
        _timeoutError = null;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('未保存：$keyError')));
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
    final rawTimeout = int.tryParse(_timeoutMs.text.trim());
    final timeoutError = _timeoutValidationError(rawTimeout);
    if (rawTimeout == null || timeoutError != null) {
      setState(() {
        _apiKeyError = null;
        _timeoutError = timeoutError;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text('未实测：$timeoutError')));
      return;
    }
    final controller = context.read<RecorderController>();
    final key = _apiKey.text.trim();
    if (key.isNotEmpty && !isAsrKeyHeaderSafe(key)) {
      const keyError = asrInvalidKeyMessage;
      setState(() {
        _apiKeyError = keyError;
        _timeoutError = null;
      });
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(const SnackBar(content: Text('未实测：$keyError')));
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

  String get _keyHint {
    return switch (_settings.apiKeyRef) {
      AsrSettings.apiKeyRefKeychain => '已保存到 Keychain；留空保持不变',
      AsrSettings.apiKeyRefFile => 'Keychain 不可用：已保存到 App 容器内 0600 文件；留空保持不变',
      AsrSettings.apiKeyRefMemory =>
        'Keychain 与容器文件均不可用：Key 仅保存在本次运行内存，重启后需重新填写',
      _ => '未设置（服务端未启用鉴权时可留空）',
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
    return Row(
      children: [
        Expanded(child: first),
        const SizedBox(width: AppSpacing.sm),
        Expanded(child: second),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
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
                  title: '录音实时转文字',
                  subtitle: _subtitle(health, detail, configured: configured),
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
                                const Text('正在检查…'),
                              ],
                            )
                          : const Text('重新检查服务'),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  const Text(
                    '只验证连通性，不会自动开启转写，也不会启动服务。',
                    key: ValueKey('settings-asr-recheck-hint'),
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                ],
                const SizedBox(height: AppSpacing.sm),
                if (!configured && _loaded)
                  const Text(
                    '先在下面填写 ASR 服务地址（例如 http://127.0.0.1:8390），'
                    '保存后开关才会可用。未配置或服务不可达时录音完全不受影响。',
                    style: TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                if (_settings.apiKeyRef == AsrSettings.apiKeyRefFile)
                  const Padding(
                    padding: EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(
                      'macOS Keychain 当前不可用（ad-hoc 签名沙箱常见），'
                      'API Key 已保存在 App 容器内的 0600 文件（仅当前用户可读）；'
                      '重启 App 后无需重新填写。',
                      style: TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                if (_settings.apiKeyRef == AsrSettings.apiKeyRefMemory)
                  const Padding(
                    padding: EdgeInsets.only(top: AppSpacing.xs),
                    child: Text(
                      'macOS Keychain 与 App 容器文件均不可用，'
                      'API Key 只保存在本进程内存，不会写入磁盘；重启 App 后需要重新填写。',
                      style: TextStyle(
                        color: AppColors.warning,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ),
                if (!_loaded)
                  const Padding(
                    padding: EdgeInsets.only(top: AppSpacing.sm),
                    child: Text(
                      '正在读取服务配置…',
                      style: TextStyle(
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
                          child: Text(preset.label),
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  const Text(
                    '快速预设只填服务地址、模型、协议与传输模式：地址不要带 /v1；'
                    'OpenAI 预设会清空语言，其余预设保留你填写的语言；'
                    '原生 /inference 固定为批量、免 Key。其余字段仍可手动修改。',
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  _AsrField(
                    key: const ValueKey('settings-asr-base-url'),
                    controller: _baseUrl,
                    label: '服务地址',
                    hint: 'http://127.0.0.1:8390',
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  _AsrField(
                    key: const ValueKey('settings-asr-api-key'),
                    controller: _apiKey,
                    label: 'API Key',
                    hint: _keyHint,
                    obscureText: !_apiKeyVisible,
                    errorText: _apiKeyError,
                    onChanged: _onKeyInputChanged,
                    suffixIcon: IconButton(
                      key: const ValueKey('settings-asr-api-key-visibility'),
                      tooltip: _apiKeyVisible ? '隐藏 API Key' : '显示 API Key',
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
                          child: const Text('清除已保存的 API Key'),
                        ),
                      )
                    else
                      Row(
                        key: const ValueKey('settings-asr-clear-key-pending'),
                        children: [
                          const Expanded(
                            child: Text(
                              '保存后将清除 API Key',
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
                            child: const Text('取消'),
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
                      label: '模型',
                      hint: '留空使用服务端默认',
                      onChanged: (_) => setState(() {}),
                    ),
                    _AsrField(
                      key: const ValueKey('settings-asr-language'),
                      controller: _language,
                      label: '语言',
                      hint: 'zh / en；留空自动',
                      onChanged: (_) => setState(() {}),
                    ),
                    stacked: stackedFields,
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  SegmentedButton<AsrApiProtocol>(
                    key: const ValueKey('settings-asr-protocol'),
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
                    const Text(
                      '原生 /inference 固定使用批量模式；API Key 可留空（匿名发送）。',
                      key: ValueKey('settings-asr-protocol-hint'),
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ],
                  const SizedBox(height: AppSpacing.sm),
                  SegmentedButton<AsrMode>(
                    key: const ValueKey('settings-asr-mode'),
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
                      label: '批量分块（秒）',
                      hint: '默认 ${AsrSettings.defaultChunkSeconds}',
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
                      label: '请求超时（毫秒）',
                      hint: '默认 ${AsrSettings.defaultTimeoutMs}',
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
                            child: const Text(
                              '有未保存的更改',
                              style: TextStyle(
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
                                  const Text('正在实测…'),
                                ],
                              )
                            : const Text('发送测试音频'),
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
                            : const Text('保存服务配置'),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  const Text(
                    '音频会发送到上面配置的 ASR 服务。转写失败、服务不可达或开关关闭时，'
                    '录音、虚拟麦克风与 Typeless 链路完全不受影响。'
                    '对本地录音点「转写 / 重新转写」也会把该录音上传到上面配置的服务'
                    '（即使实时开关关闭）。「发送测试音频」会用 1.5 秒代码合成音向当前'
                    '表单地址发一次真实上传；它不会开启开关，也不代表流式模式可用。',
                    style: TextStyle(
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

  static String _subtitle(
    AsrServiceHealth health,
    String? detail, {
    required bool configured,
  }) {
    if (!configured) {
      return detail ?? '未配置 ASR 服务；填写地址后即可开启。';
    }
    switch (health) {
      case AsrServiceHealth.unknown:
        return '正在读取服务配置…';
      case AsrServiceHealth.unavailable:
        return detail ?? 'ASR 服务不可用，功能已停用；录音不受影响。';
      case AsrServiceHealth.starting:
        return detail ?? '正在连接 ASR 服务…录音中实时显示初稿。';
      case AsrServiceHealth.ready:
        return detail ?? 'ASR 服务已就绪。录音中实时显示初稿，结束后整段精修。';
      case AsrServiceHealth.failed:
        return detail ?? 'ASR 服务会话中断；录音不受影响。';
      case AsrServiceHealth.stopped:
        return '开启后录音中实时显示文字初稿，结束后整段精修。默认关闭。';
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
          const Padding(
            padding: EdgeInsets.only(top: AppSpacing.xxs),
            child: Text(
              '只证明服务接受上传并返回了响应；流式模式仍需真实录音验证。',
              style: TextStyle(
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
        labelText: widget.label,
        hintText: widget.hint,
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
