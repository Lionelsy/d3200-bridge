import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../audio/audio_profile.dart';
import '../../platform/asr_config.dart';
import '../../platform/asr_service.dart';
import '../../platform/bridge_health.dart';
import '../../platform/bridge_log.dart';
import '../../platform/bridge_service.dart';
import '../../platform/login_item_service.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/section_group.dart';
import '../widgets/widgets.dart';

/// Row-end secondary text action: 32 pt tall, with the label flush to the
/// content column's right edge.
///
/// The shared [TextButton] theme pads 12 pt on both sides, which leaves the
/// visible label short of the switches and hairlines in the same column. The
/// 8 pt left padding keeps the tap target clear of the text it follows.
const ButtonStyle _rowActionStyle = ButtonStyle(
  minimumSize: WidgetStatePropertyAll(Size(0, AppLayout.controlMd)),
  padding: WidgetStatePropertyAll(
    EdgeInsets.only(left: AppSpacing.sm, right: 0),
  ),
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

/// Recording settings apply to the next recording.
///
/// B1 layout (visual spec §6.3): a flat 「偏好设置」 page, max content 680.
/// Preference [SectionGroup]s plus a diagnostics group for the bridge log.
/// The page must never render a standalone 「设置」 (the navigation label owns
/// that word) and never uses [SurfaceCard].
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  static const double _maxContentWidth = 680;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();

    return AppPageScaffold(
      title: '偏好设置',
      maxContentWidth: _maxContentWidth,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          AppSpacing.sm,
          AppSpacing.xl,
          AppSpacing.xl,
        ),
        children: [
          const SectionLabel('传输'),
          SectionGroup(
            key: const ValueKey('settings-transfer-group'),
            child: _SettingsSwitch(
              title: '自动传输',
              subtitle: c.autoTransferActive ? '正在传输设备端未导出录音…' : '自动下载设备上的历史录音',
              value: c.autoRealtime,
              onChanged: c.setAutoRealtime,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('录音声场'),
          SectionGroup(
            key: const ValueKey('settings-audio-profile-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SegmentedButton<AudioProfile>(
                  segments: [
                    for (final profile in AudioProfile.values)
                      ButtonSegment(value: profile, label: Text(profile.label)),
                  ],
                  selected: {c.audioProfile},
                  showSelectedIcon: false,
                  onSelectionChanged: (selection) {
                    if (selection.isNotEmpty) {
                      c.setAudioProfile(selection.first);
                    }
                  },
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  c.audioProfile.description,
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                const Text(
                  '只影响虚拟麦克风输出，不改变设备内的原始录音。',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('录音保留'),
          SectionGroup(
            key: const ValueKey('settings-device-retention-group'),
            child: _SettingsSwitch(
              title: '用完删除设备录音',
              subtitle:
                  '作为麦克风录完后，仅当本 App 开始并正常结束、且 Mac 本地副本完整校验'
                  '通过时，才删除设备内的本次录音。设备按键开始、暂停过或断连过的录音保留；'
                  'Mac 副本和文字稿保留。该开关默认开启。',
              value: c.autoDeleteDeviceRecordings,
              onChanged: c.setAutoDeleteDeviceRecordings,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('实时转写'),
          const SectionGroup(
            key: ValueKey('settings-asr-group'),
            child: _AsrSection(),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('音频链路'),
          SectionGroup(
            key: const ValueKey('settings-audio-pipeline-group'),
            child: Column(
              children: [
                // The group already contributes the label→row rhythm; the
                // first InfoRow must not add a second 8 pt top padding or the
                // 音频链路 title-to-first-row ink gap reaches 30 pt.
                const InfoRow(
                  label: '虚拟麦克风',
                  value: virtualMicDeviceName,
                  padding: EdgeInsets.only(bottom: AppSpacing.sm),
                ),
                const Divider(),
                const InfoRow(label: '格式', value: '48 kHz / PCM16 / 单声道'),
                const Divider(),
                // Live helper health. The app cannot tell "engine running"
                // from "audio reaching soundcore Work", so this renders the
                // helper's own verdict (missing driver / engine failure /
                // readback degraded) instead of a hardcoded placeholder.
                Consumer<RecorderController>(
                  builder: (_, controller, _) =>
                      _BridgeStatusRow(health: controller.bridgeHealth),
                ),
                const Divider(),
                const InfoRow(label: '目标设备', value: virtualMicDeviceName),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('诊断'),
          SectionGroup(
            key: const ValueKey('settings-diagnostics-group'),
            child: const _BridgeLogRow(),
          ),
          const SizedBox(height: AppSpacing.lg),
          // Kept after the read-only diagnostics row: the existing settings
          // groups must all stay above the fold at 720x1600 with 2x text, and
          // this group is the only one that may scroll into view.
          const SectionLabel('启动与窗口'),
          const SectionGroup(
            key: ValueKey('settings-startup-group'),
            child: _StartupSection(),
          ),
        ],
      ),
    );
  }
}

/// Bridge log actions: one tap to reveal the sandbox log, one to copy its
/// tail for a bug report. Both are disabled until the helper has written it.
class _BridgeLogRow extends StatelessWidget {
  const _BridgeLogRow();

  static void _toast(BuildContext context, String text) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(BuildContext context) async {
    final file = BridgeService.instance.logFile;
    try {
      final result = await Process.run('open', [file.path]);
      if (result.exitCode != 0 && context.mounted) {
        _toast(context, '无法打开桥接日志');
      }
    } catch (_) {
      if (context.mounted) _toast(context, '无法打开桥接日志');
    }
  }

  Future<void> _copy(BuildContext context) async {
    try {
      final text = await readBridgeLogTail(BridgeService.instance.logFile);
      if (!context.mounted) return;
      if (text.isEmpty) {
        _toast(context, '桥接日志为空');
        return;
      }
      await Clipboard.setData(ClipboardData(text: text));
      if (context.mounted) _toast(context, '已复制最近 $bridgeLogTailLines 行');
    } catch (_) {
      if (context.mounted) _toast(context, '无法读取桥接日志');
    }
  }

  @override
  Widget build(BuildContext context) {
    final exists = BridgeService.instance.logFile.existsSync();
    final title = const Text('桥接日志', style: AppType.rowTitle);
    final subtitle = Text(
      exists ? '用于诊断 soundcore Work 无声、helper 重启等问题' : '还没有日志；桥接启动后会生成',
      style: const TextStyle(
        color: AppColors.textMuted,
        fontSize: 12,
        height: 1.3,
      ),
    );
    final actions = Wrap(
      spacing: AppSpacing.xs,
      children: [
        TextButton(
          key: const ValueKey('settings-bridge-log-copy'),
          style: _rowActionStyle,
          onPressed: exists ? () => _copy(context) : null,
          child: const Text('复制最近 50 行'),
        ),
        TextButton(
          key: const ValueKey('settings-bridge-log-open'),
          style: _rowActionStyle,
          onPressed: exists ? () => _open(context) : null,
          child: const Text('打开'),
        ),
      ],
    );
    // At the default text size the two actions sit at the row end, level with
    // the title block instead of floating below the description. Large text
    // keeps its own right-aligned line so the copy never squeezes.
    if (MediaQuery.textScalerOf(context).scale(14) > 18) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          title,
          const SizedBox(height: AppSpacing.xxs),
          subtitle,
          const SizedBox(height: AppSpacing.xs),
          Align(alignment: Alignment.centerRight, child: actions),
        ],
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              title,
              const SizedBox(height: AppSpacing.xxs),
              subtitle,
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        actions,
      ],
    );
  }
}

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
  final TextEditingController _apiKey = TextEditingController();
  final TextEditingController _model = TextEditingController();
  final TextEditingController _language = TextEditingController();
  final TextEditingController _chunkSeconds = TextEditingController();
  final TextEditingController _timeoutMs = TextEditingController();

  AsrMode _mode = AsrMode.auto;
  AsrSettings _settings = const AsrSettings();
  bool _loaded = false;
  bool _saving = false;
  bool _probing = false;
  bool _clearKey = false;

  /// Whether the API Key field currently holds a new key. A non-empty field
  /// means the next save overwrites instead of clearing, so the clear/undo
  /// area is hidden while it is true.
  bool _apiKeyHasText = false;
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
    setState(() {
      _settings = settings;
      _baseUrl.text = settings.baseUrl;
      _model.text = settings.model;
      _language.text = settings.language;
      _chunkSeconds.text = '${settings.chunkSeconds}';
      _timeoutMs.text = '${settings.timeoutMs}';
      _mode = settings.mode;
      _chunkError = null;
      _timeoutError = null;
      _loaded = true;
    });
  }

  Future<void> _save() async {
    if (_saving || _probing) return;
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
    final timeoutError =
        timeout == null ||
            timeout < AsrSettings.minTimeoutMs ||
            timeout > AsrSettings.maxTimeoutMs
        ? '请求超时需为 ${AsrSettings.minTimeoutMs}–${AsrSettings.maxTimeoutMs} 毫秒'
              '（即 1–120 秒，默认 ${AsrSettings.defaultTimeoutMs}）'
        : null;
    if (chunkError != null || timeoutError != null) {
      setState(() {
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
    final candidate = _settings.copyWith(
      enabled: controller.asrEnabled,
      baseUrl: _baseUrl.text,
      model: _model.text,
      language: _language.text,
      mode: _mode,
      chunkSeconds: chunk!,
      timeoutMs: timeout!,
    );
    setState(() {
      _saving = true;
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
      setState(() {
        _settings = result.settings;
        _baseUrl.text = result.settings.baseUrl;
        _model.text = result.settings.model;
        _language.text = result.settings.language;
        _chunkSeconds.text = '${result.settings.chunkSeconds}';
        _timeoutMs.text = '${result.settings.timeoutMs}';
        _mode = result.settings.mode;
        _apiKey.clear();
        _apiKeyHasText = false;
        _clearKey = false;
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
    if (_probing || _saving) return;
    final controller = context.read<RecorderController>();
    setState(() => _probing = true);
    try {
      await controller.probeAsrEnvironment();
    } finally {
      if (mounted) setState(() => _probing = false);
    }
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
    if (hasText == _apiKeyHasText && !(hasText && _clearKey)) return;
    setState(() {
      _apiKeyHasText = hasText;
      if (hasText) _clearKey = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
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
                          ? const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                                SizedBox(width: 6),
                                Text('正在检查…'),
                              ],
                            )
                          : const Text('重新检查服务'),
                    ),
                  ),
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
                  _AsrField(
                    key: const ValueKey('settings-asr-base-url'),
                    controller: _baseUrl,
                    label: '服务地址',
                    hint: 'http://127.0.0.1:8390',
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  _AsrField(
                    key: const ValueKey('settings-asr-api-key'),
                    controller: _apiKey,
                    label: 'API Key',
                    hint: _keyHint,
                    obscureText: true,
                    onChanged: _onKeyInputChanged,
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
                  const SizedBox(height: AppSpacing.xs),
                  Row(
                    children: [
                      Expanded(
                        child: _AsrField(
                          key: const ValueKey('settings-asr-model'),
                          controller: _model,
                          label: '模型',
                          hint: '留空使用服务端默认',
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: _AsrField(
                          key: const ValueKey('settings-asr-language'),
                          controller: _language,
                          label: '语言',
                          hint: 'zh / en；留空自动',
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  SegmentedButton<AsrMode>(
                    key: const ValueKey('settings-asr-mode'),
                    segments: [
                      for (final mode in AsrMode.values)
                        ButtonSegment(value: mode, label: Text(mode.label)),
                    ],
                    selected: {_mode},
                    showSelectedIcon: false,
                    onSelectionChanged: _saving
                        ? null
                        : (selection) {
                            if (selection.isNotEmpty) {
                              setState(() => _mode = selection.first);
                            }
                          },
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Row(
                    children: [
                      Expanded(
                        child: _AsrField(
                          key: const ValueKey('settings-asr-chunk-seconds'),
                          controller: _chunkSeconds,
                          label: '批量分块（秒）',
                          hint: '默认 ${AsrSettings.defaultChunkSeconds}',
                          keyboardType: TextInputType.number,
                          errorText: _chunkError,
                          onChanged: (_) {
                            if (_chunkError != null) {
                              setState(() => _chunkError = null);
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: _AsrField(
                          key: const ValueKey('settings-asr-timeout-ms'),
                          controller: _timeoutMs,
                          label: '请求超时（毫秒）',
                          hint: '默认 ${AsrSettings.defaultTimeoutMs}',
                          keyboardType: TextInputType.number,
                          errorText: _timeoutError,
                          onChanged: (_) {
                            if (_timeoutError != null) {
                              setState(() => _timeoutError = null);
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton(
                      key: const ValueKey('settings-asr-save'),
                      onPressed: _saving || _probing ? null : _save,
                      child: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('保存服务配置'),
                    ),
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  const Text(
                    '音频会发送到上面配置的 ASR 服务。转写失败、服务不可达或开关关闭时，'
                    '录音、虚拟麦克风与 Typeless 链路完全不受影响。',
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 12,
                      height: 1.3,
                    ),
                  ),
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

class _AsrField extends StatelessWidget {
  const _AsrField({
    super.key,
    required this.controller,
    required this.label,
    required this.hint,
    this.obscureText = false,
    this.keyboardType,
    this.errorText,
    this.onChanged,
  });

  final TextEditingController controller;
  final String label;
  final String hint;
  final bool obscureText;
  final TextInputType? keyboardType;
  final String? errorText;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      obscureText: obscureText,
      keyboardType: keyboardType,
      onChanged: onChanged,
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        isDense: true,
        labelText: label,
        hintText: hint,
        errorText: errorText,
        hintStyle: const TextStyle(fontSize: 12),
        border: const OutlineInputBorder(),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.sm,
        ),
      ),
    );
  }
}

/// 「桥接状态」 plus the unconfirmed axes, cause and next action.
///
/// Only an end-to-end ready bridge may read as a bare 「正常」. Engine, TCP and
/// readback are reported independently; whenever one is missing the row shows
/// which axis is not up and what to do next. The legacy [BridgeHealth.detail]
/// is deliberately not rendered: an old 「回读正常」 string must not mask an
/// unconfirmed link.
///
/// A failed bridge has no restart button: the bridge service exposes no
/// `restart()` (the helper respawns on its own retry ladder), and the page
/// must not offer an action that does not exist.
class _BridgeStatusRow extends StatelessWidget {
  const _BridgeStatusRow({required this.health});

  final BridgeHealth health;

  @override
  Widget build(BuildContext context) {
    final failed = health.isFailed;
    final explain = health.needsExplanation;
    final reason = health.reason;
    final nextStep = health.nextStep;
    final color = failed ? AppColors.danger : AppColors.warning;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoRow(
          key: const ValueKey('settings-bridge-status'),
          label: '桥接状态',
          value: health.label,
        ),
        if (explain) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Text(
              health.axisSummary,
              key: const ValueKey('settings-bridge-axes'),
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
          if (reason != null)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.xxs),
              child: Text(
                reason,
                key: const ValueKey('settings-bridge-reason'),
                style: TextStyle(color: color, fontSize: 12, height: 1.3),
              ),
            ),
          if (nextStep != null)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Text(
                nextStep,
                key: const ValueKey('settings-bridge-next-step'),
                style: TextStyle(color: color, fontSize: 12, height: 1.3),
              ),
            ),
        ],
      ],
    );
  }
}

/// 「启动与窗口」: login item (system state only) plus the two persisted window
/// preferences. The login-item switch is never optimistic: its value is the
/// last status read from macOS, and register/unregister is followed by a
/// mandatory re-read.
class _StartupSection extends StatefulWidget {
  const _StartupSection();

  @override
  State<_StartupSection> createState() => _StartupSectionState();
}

class _StartupSectionState extends State<_StartupSection> {
  @override
  void initState() {
    super.initState();
    // Mount only reads the status. Post-frame keeps notifyListeners() out of
    // the first build and makes opening the page unable to change login items.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(context.read<RecorderController>().refreshLoginItemStatus());
    });
  }

  void _toast(String message) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _setLaunchAtLogin(bool value) async {
    final controller = context.read<RecorderController>();
    final result = await controller.setLaunchAtLogin(value);
    if (!mounted || result.ok) return;
    _toast(result.message);
  }

  Future<void> _setSilentStart(bool value) async {
    final controller = context.read<RecorderController>();
    final result = await controller.setSilentStart(value);
    if (!mounted || result.ok) return;
    _toast(result.message);
  }

  Future<void> _setHideOnClose(bool value) async {
    final controller = context.read<RecorderController>();
    final result = await controller.setHideOnClose(value);
    if (!mounted || result.ok) return;
    _toast(result.message);
  }

  Future<void> _openLoginItems() async {
    final controller = context.read<RecorderController>();
    final opened = await controller.openLoginItemsSettings();
    if (!mounted || opened) return;
    _toast('无法打开登录项设置，请手动打开「系统设置 → 通用 → 登录项」。');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final state = c.loginItemState;
    final status = state?.status;
    final detail = state?.detail;
    final busy = c.loginItemBusy;
    final showApproval = status == LoginItemStatus.requiresApproval;
    final showError = status == LoginItemStatus.error;
    final showUnsupported = status == LoginItemStatus.unsupported;
    final statusColor = switch (status) {
      LoginItemStatus.requiresApproval => AppColors.warning,
      LoginItemStatus.error => AppColors.danger,
      LoginItemStatus.unsupported => AppColors.textMuted,
      _ => AppColors.textSecondary,
    };
    final statusText = busy ? '正在处理登录项状态…' : state?.label ?? '正在读取登录项状态…';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSwitch(
          key: const ValueKey('settings-launch-at-login'),
          title: '登录时自动启动',
          subtitle: '登录 macOS 后自动在菜单栏启动（使用系统登录项）。',
          // Drive the switch only by the system status. requiresApproval is
          // "registered but still needs the user", so it also shows as on.
          value: state?.isEnabled ?? false,
          onChanged: (!busy && (state?.canToggle ?? false))
              ? _setLaunchAtLogin
              : null,
        ),
        // The page lives in an IndexedStack and reads the login-item status
        // only on mount, so after the user approves the item in System
        // Settings this read-only refresh is the way back to an accurate
        // status. It never registers or unregisters. The error state already
        // owns an equivalent 重试 action below, so do not show both.
        //
        // Status and refresh share one line: the action stays at the row end
        // instead of floating between the status and the next divider.
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.xs),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  statusText,
                  key: const ValueKey('settings-login-item-status'),
                  style: TextStyle(
                    color: statusColor,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ),
              if (state != null && !busy && !showUnsupported && !showError)
                TextButton(
                  key: const ValueKey('settings-login-item-refresh'),
                  style: _rowActionStyle,
                  onPressed: () {
                    unawaited(c.refreshLoginItemStatus());
                  },
                  child: const Text('刷新状态'),
                ),
            ],
          ),
        ),
        if (detail != null && (showError || showUnsupported))
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              detail,
              key: const ValueKey('settings-login-item-detail'),
              style: TextStyle(
                color: showError ? AppColors.danger : AppColors.textMuted,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
        if (showApproval) ...[
          const Padding(
            padding: EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              '系统已登记，但还需要允许本 App。请打开登录项设置并开启本 App。',
              key: ValueKey('settings-login-item-approval'),
              style: TextStyle(
                color: AppColors.warning,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey('settings-open-login-items'),
              style: _rowActionStyle,
              onPressed: busy ? null : _openLoginItems,
              child: const Text('打开登录项设置'),
            ),
          ),
        ],
        if (showError)
          Align(
            alignment: Alignment.centerRight,
            child: TextButton(
              key: const ValueKey('settings-login-item-retry'),
              style: _rowActionStyle,
              onPressed: busy
                  ? null
                  : () {
                      unawaited(c.refreshLoginItemStatus());
                    },
              child: const Text('重试'),
            ),
          ),
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-silent-start'),
          title: '静默启动',
          subtitle: '启动后只显示菜单栏图标，不自动打开主窗口。仍可从菜单栏打开工作台。',
          value: c.silentStart,
          onChanged: c.settingsReady ? _setSilentStart : null,
        ),
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-hide-on-close'),
          title: '关闭窗口时隐藏到菜单栏',
          subtitle: c.hideOnClose
              ? '点关闭按钮时隐藏主窗口，App 和菜单栏图标继续运行。'
              : '点关闭按钮时退出 App。录音中会先安全结束本次录音，不会截断设备文件。',
          value: c.hideOnClose,
          onChanged: c.settingsReady ? _setHideOnClose : null,
        ),
      ],
    );
  }
}

class _SettingsSwitch extends StatelessWidget {
  const _SettingsSwitch({
    super.key,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
    this.subtitleColor = AppColors.textSecondary,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  /// Usually [AppColors.textSecondary]; a row whose subtitle carries a
  /// degraded/failed reason passes [AppColors.warning] or [AppColors.danger].
  final Color subtitleColor;

  @override
  Widget build(BuildContext context) {
    // Merge the title/subtitle with the Switch's own `toggled` semantics so a
    // screen reader announces "自动传输 … 开关，开" instead of a bare toggle.
    return MergeSemantics(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: AppType.rowTitle),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  subtitle,
                  style: TextStyle(
                    color: subtitleColor,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          ),
          // A 40×24 slot keeps the 24 pt track level with the title's first
          // line instead of stretching the row to the Material switch's 48 pt
          // tap target. [AppSwitch] keeps a real Material `Switch` so the
          // shared switchTheme colours and the type the settings tests tap
          // stay in place.
          const SizedBox(width: AppSpacing.md),
          AppSwitch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}
