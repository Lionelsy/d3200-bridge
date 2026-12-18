import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../audio/audio_profile.dart';
import '../../platform/app_paths.dart';
import '../../platform/asr_config.dart';
import '../../platform/asr_service.dart';
import '../../platform/asr_transport.dart';
import '../../platform/audio_input_service.dart';
import '../../platform/bridge_health.dart';
import '../../platform/bridge_log.dart';
import '../../platform/bridge_service.dart';
import '../../platform/diagnostics_export.dart';
import '../../platform/login_item_service.dart';
import '../../platform/system_notification.dart';
import '../../platform/transcription_presets.dart';
import '../../platform/wifi_network_service.dart';
import '../../state/app_settings_store.dart';
import '../../state/device_delete_status.dart';
import '../../state/export_catalog.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/section_group.dart';
import '../widgets/self_test_dialog.dart';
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
/// Visual-spec layout (§6.3): a flat 「偏好设置」 page, max content 680.
/// Preference [SectionGroup]s plus a diagnostics group for the bridge log.
/// The page must never render a standalone 「设置」 (the navigation label owns
/// that word) and never uses [SurfaceCard].
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    this.bridgeLogFile,
    this.bridgeHealth,
    this.canAutoJoinProbe,
    this.pickDiagnosticsDirectory,
    this.exportDiagnosticsBundle,
    this.quarantineDirectory,
    this.openDirectoryPath,
  });

  static const double _maxContentWidth = 680;

  /// Test seam: the log file the 诊断 row reads.
  ///
  /// Production leaves this null and the row reads the bridge service's
  /// per-user log. A widget test points it at an isolated temporary file
  /// instead of touching the developer's real log.
  @visibleForTesting
  final File? bridgeLogFile;

  /// Test seam: the health signal that refreshes the log row.
  ///
  /// Production leaves this null and the row follows the bridge service's
  /// notifier; a test owns the value so the「log appears later」edge can be
  /// staged deterministically.
  @visibleForTesting
  final ValueListenable<BridgeHealth>? bridgeHealth;

  /// Test seam: whether this Mac may join the device hotspot automatically.
  ///
  /// Production leaves this null and asks [WifiNetworkService.instance].
  @visibleForTesting
  final Future<bool> Function()? canAutoJoinProbe;

  /// Test seam for the diagnostics bundle's destination picker.
  @visibleForTesting
  final Future<String?> Function()? pickDiagnosticsDirectory;

  /// Test seam for writing the diagnostics bundle.
  @visibleForTesting
  final Future<DiagnosticsExportResult> Function(String destinationPath)?
  exportDiagnosticsBundle;

  /// Test seam for resolving the quarantine directory under the exports root.
  @visibleForTesting
  final Future<Directory> Function()? quarantineDirectory;

  /// Test seam for opening a directory in the system file manager.
  @visibleForTesting
  final Future<bool> Function(String path)? openDirectoryPath;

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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  title: '自动传输',
                  subtitle: c.autoTransferActive
                      ? '正在传输设备端未导出录音…'
                      : '自动下载设备上的历史录音',
                  value: c.autoRealtime,
                  onChanged: c.setAutoRealtime,
                ),
                _AutoJoinSoftApRow(canAutoJoinProbe: canAutoJoinProbe),
              ],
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
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  key: const ValueKey('settings-auto-delete'),
                  title: '用完删除设备录音',
                  subtitle:
                      '作为麦克风录完后，仅当本 App 开始并正常结束、且 Mac 本地副本完整校验'
                      '通过时，才删除设备内的本次录音。设备按键开始、暂停过或断连过的录音保留；'
                      'Mac 副本和文字稿保留。该开关默认开启。',
                  value: c.autoDeleteDeviceRecordings,
                  onChanged: c.setAutoDeleteDeviceRecordings,
                ),
                const Divider(height: AppSpacing.xxl),
                _SettingsSwitch(
                  key: const ValueKey('settings-auto-wav'),
                  title: '同时保留 WAV 副本',
                  subtitle:
                      '默认关闭：录音只保留原始 .opus；播放与分享按需生成 .ogg，转写由 ASR 服务'
                      '处理。开启后新录音额外生成 48 kHz WAV（约 5.76 MB/分钟）。历史 WAV 仍可在'
                      '「清理 WAV 副本」中删除。',
                  value: c.autoGenerateWav,
                  onChanged: c.settingsReady ? c.setAutoGenerateWav : null,
                ),
              ],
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
                // Default-input detection: the group also states the two
                // identities the user confuses — the Bluetooth device and the
                // virtual microphone — plus the current system default input.
                const Divider(),
                Consumer<RecorderController>(
                  builder: (_, controller, _) => _AudioInputRows(
                    connected: controller.connected,
                    recording: controller.recording,
                    bound: controller.bound,
                    status: controller.audioInput,
                    onFixDefaultInput: controller.fixDefaultInput,
                  ),
                ),
                const Divider(height: AppSpacing.xxl),
                _AutoRestoreGuardSwitch(
                  value: c.autoRestoreDefaultInput,
                  ready: c.settingsReady,
                  onSet: c.setAutoRestoreDefaultInput,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('诊断'),
          SectionGroup(
            key: const ValueKey('settings-diagnostics-group'),
            child: Column(
              // Stretch keeps `_BridgeLogRow`'s width constraint (and with it
              // the copy/open right edge) exactly as it was before the entry
              // below was added.
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _BridgeLogRow(logFile: bridgeLogFile, health: bridgeHealth),
                const _DiagnosticsDivider(),
                const _MonitorSleepRow(),
                const _DiagnosticsDivider(),
                _DiagnosticsActions(
                  pickDiagnosticsDirectory: pickDiagnosticsDirectory,
                  exportDiagnosticsBundle: exportDiagnosticsBundle,
                  quarantineDirectory: quarantineDirectory,
                  openDirectoryPath: openDirectoryPath,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('提醒'),
          const SectionGroup(
            key: ValueKey('settings-notifications-group'),
            child: _NotificationsSection(),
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
///
/// The row rebuilds on the bridge's health signal: the helper's first log
/// lines are what create the file, so the existence check must run again when
/// the helper reports instead of freezing on the first frame's answer.
class _BridgeLogRow extends StatelessWidget {
  const _BridgeLogRow({this.logFile, this.health});

  /// Injected by [SettingsScreen]'s test seams; null means production, where
  /// the row reads the bridge service's per-user log.
  final File? logFile;

  /// Injected by [SettingsScreen]'s test seams; null means production, where
  /// the row follows the bridge service's health notifier.
  final ValueListenable<BridgeHealth>? health;

  File get _file => logFile ?? BridgeService.instance.logFile;

  ValueListenable<BridgeHealth> get _health =>
      health ?? BridgeService.instance.health;

  static void _toast(BuildContext context, String text) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    messenger
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _open(BuildContext context) async {
    try {
      final result = await Process.run('open', [_file.path]);
      if (result.exitCode != 0 && context.mounted) {
        _toast(context, '无法打开桥接日志');
      }
    } catch (_) {
      if (context.mounted) _toast(context, '无法打开桥接日志');
    }
  }

  Future<void> _copy(BuildContext context) async {
    try {
      final text = await readBridgeLogTail(_file);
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
    return ValueListenableBuilder<BridgeHealth>(
      valueListenable: _health,
      builder: (context, _, _) {
        final exists = _file.existsSync();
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
          runSpacing: AppSpacing.sm,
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
        // At the default text size the two actions sit at the row end, level
        // with the title block instead of floating below the description.
        // Large text keeps its own right-aligned line so the copy never
        // squeezes.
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
      },
    );
  }
}

void _showSettingsToast(BuildContext context, String text) {
  final messenger = ScaffoldMessenger.maybeOf(context);
  messenger
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
}

/// 「导出时自动连接设备热点」：only rendered when this Mac can auto-join.
///
/// The capability probe runs when the settings page becomes visible for the
/// first time (and again after it was hidden and shown again). A page that
/// sits offstage inside the shell's `IndexedStack` must not query Wi-Fi.
class _AutoJoinSoftApRow extends StatefulWidget {
  const _AutoJoinSoftApRow({this.canAutoJoinProbe});

  final Future<bool> Function()? canAutoJoinProbe;

  @override
  State<_AutoJoinSoftApRow> createState() => _AutoJoinSoftApRowState();
}

class _AutoJoinSoftApRowState extends State<_AutoJoinSoftApRow> {
  bool _wasVisible = false;
  int _revision = 0;
  bool _available = false;
  bool? _value;
  bool _saving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = Visibility.of(context);
    if (visible && !_wasVisible) {
      _wasVisible = true;
      unawaited(_probe());
    } else if (!visible) {
      _wasVisible = false;
      _revision++;
    }
  }

  Future<void> _probe() async {
    final revision = ++_revision;
    bool available = false;
    try {
      final probe =
          widget.canAutoJoinProbe ??
          () => WifiNetworkService.instance.canAutoJoin;
      available = await probe();
    } catch (_) {
      available = false;
    }
    if (!mounted || revision != _revision) return;
    if (!available) {
      setState(() {
        _available = false;
        _value = null;
      });
      return;
    }
    AppSettings settings;
    try {
      settings = await AppSettingsStore.load();
    } catch (_) {
      settings = const AppSettings();
    }
    if (!mounted || revision != _revision) return;
    setState(() {
      _available = true;
      _value = settings.autoJoinSoftAp;
    });
  }

  Future<void> _toggle(bool next) async {
    final previous = _value;
    if (previous == null || _saving) return;
    setState(() {
      _value = next;
      _saving = true;
    });
    try {
      await AppSettingsStore.update(
        (current) => current.copyWith(autoJoinSoftAp: next),
        strict: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _value = previous;
        _saving = false;
      });
      _showSettingsToast(context, '保存失败：无法写入设置');
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final value = _value;
    if (!_available || value == null) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Divider(height: AppSpacing.xxl),
        _SettingsSwitch(
          key: const ValueKey('settings-auto-join-softap'),
          title: '导出时自动连接设备热点',
          subtitle:
              '默认关闭：批量导出时尝试自动连接设备热点。自动连接失败或无权限时会回退到'
              '手动加入，并在导出弹窗提供「打开 Wi-Fi 设置」引导；下次导出时生效。',
          value: value,
          onChanged: _saving ? null : _toggle,
        ),
      ],
    );
  }
}

/// 「防止蓝牙耳机抢走麦克风」：waits for the write before re-enabling so a
/// double click cannot call the controller twice.
class _AutoRestoreGuardSwitch extends StatefulWidget {
  const _AutoRestoreGuardSwitch({
    required this.value,
    required this.ready,
    required this.onSet,
  });

  final bool value;
  final bool ready;
  final Future<void> Function(bool value) onSet;

  @override
  State<_AutoRestoreGuardSwitch> createState() =>
      _AutoRestoreGuardSwitchState();
}

class _AutoRestoreGuardSwitchState extends State<_AutoRestoreGuardSwitch> {
  bool _saving = false;

  Future<void> _toggle(bool next) async {
    if (_saving || !widget.ready) return;
    setState(() => _saving = true);
    try {
      await widget.onSet(next);
    } catch (_) {
      // The audio-input adapter never throws; keep the switch usable anyway.
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _SettingsSwitch(
      key: const ValueKey('settings-auto-restore-input'),
      title: '防止蓝牙耳机抢走麦克风',
      subtitle:
          '默认关闭：即默认输入守护（自动切回默认输入）。仅当你原本使用 '
          '$virtualMicDeviceName 作为默认输入，且因蓝牙耳机戴上或摘下被系统切走时，'
          '尝试自动切回；手动切换输入时通常不会自动切回，实际表现取决于系统如何触发切换。',
      value: widget.value,
      onChanged: (widget.ready && !_saving) ? _toggle : null,
    );
  }
}

class _DiagnosticsDivider extends StatelessWidget {
  const _DiagnosticsDivider();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: AppSpacing.sm),
      child: Divider(height: 1, thickness: 1),
    );
  }
}

/// 「空闲时暂停回读监听」: persisted as `monitorSleepWhenIdle`, applied on the
/// next bridge start.
class _MonitorSleepRow extends StatefulWidget {
  const _MonitorSleepRow();

  @override
  State<_MonitorSleepRow> createState() => _MonitorSleepRowState();
}

class _MonitorSleepRowState extends State<_MonitorSleepRow> {
  bool? _value;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    AppSettings settings;
    try {
      settings = await AppSettingsStore.load();
    } catch (_) {
      settings = const AppSettings();
    }
    if (!mounted) return;
    setState(() => _value = settings.monitorSleepWhenIdle);
  }

  Future<void> _toggle(bool next) async {
    final previous = _value;
    if (previous == null || _saving) return;
    setState(() {
      _value = next;
      _saving = true;
    });
    try {
      await AppSettingsStore.update(
        (current) => current.copyWith(monitorSleepWhenIdle: next),
        strict: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _value = previous;
        _saving = false;
      });
      _showSettingsToast(context, '保存失败：无法写入设置');
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final value = _value;
    if (value == null) return const SizedBox.shrink();
    return _SettingsSwitch(
      key: const ValueKey('settings-monitor-idle-sleep'),
      title: '空闲时暂停回读监听',
      subtitle:
          '默认开启：空闲时暂停回读监听，通常可让菜单栏麦克风指示灯熄灭；极端情况下录音开头'
          '可能延迟恢复。下次桥接启动后生效。',
      value: value,
      onChanged: _saving ? null : _toggle,
    );
  }
}

/// 诊断 group's action row: self-test, diagnostics export, quarantine folder
/// and the device-copy recheck dialog.
class _DiagnosticsActions extends StatefulWidget {
  const _DiagnosticsActions({
    this.pickDiagnosticsDirectory,
    this.exportDiagnosticsBundle,
    this.quarantineDirectory,
    this.openDirectoryPath,
  });

  final Future<String?> Function()? pickDiagnosticsDirectory;
  final Future<DiagnosticsExportResult> Function(String destinationPath)?
  exportDiagnosticsBundle;
  final Future<Directory> Function()? quarantineDirectory;
  final Future<bool> Function(String path)? openDirectoryPath;

  @override
  State<_DiagnosticsActions> createState() => _DiagnosticsActionsState();
}

class _DiagnosticsActionsState extends State<_DiagnosticsActions> {
  bool _exporting = false;

  Future<String?> _defaultPickDirectory() {
    return getDirectoryPath(
      confirmButtonText: '保存',
      canCreateDirectories: true,
    );
  }

  Future<DiagnosticsExportResult> _defaultExport(String destinationPath) {
    return DiagnosticsExporter.instance.exportBundle(
      destinationPath: destinationPath,
    );
  }

  Future<Directory> _defaultQuarantineDirectory() async {
    final exports = await AppPaths.exportsDirectory();
    return Directory(p.join(exports.path, '.quarantine'));
  }

  Future<bool> _defaultOpenDirectory(String path) async {
    final result = await Process.run('open', [path]);
    return result.exitCode == 0;
  }

  Future<void> _exportDiagnostics() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final pick = widget.pickDiagnosticsDirectory ?? _defaultPickDirectory;
      final directory = await pick();
      if (directory == null || !mounted) return;
      final export = widget.exportDiagnosticsBundle ?? _defaultExport;
      final result = await export(directory);
      if (!mounted) return;
      _showSettingsToast(
        context,
        '已导出诊断包：${p.basename(result.path)}（${result.bytes} 字节，已脱敏）',
      );
    } catch (_) {
      if (mounted) {
        _showSettingsToast(
          context,
          '导出失败：无法写入诊断包。请检查目标文件夹的写入权限，或重新选择文件夹后重试。',
        );
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _openQuarantine() async {
    try {
      final resolve =
          widget.quarantineDirectory ?? _defaultQuarantineDirectory;
      final directory = await resolve();
      if (!mounted) return;
      if (!directory.existsSync()) {
        _showSettingsToast(
          context,
          '尚未创建隔离目录：当新录音与已有录音编号重复、需要隔离旧文件时才会创建。',
        );
        return;
      }
      final open = widget.openDirectoryPath ?? _defaultOpenDirectory;
      final opened = await open(directory.path);
      if (!mounted) return;
      if (!opened) _showSettingsToast(context, _quarantineOpenFailureToast);
    } catch (_) {
      if (mounted) _showSettingsToast(context, _quarantineOpenFailureToast);
    }
  }

  Future<void> _openDeviceRecheck() async {
    final controller = context.read<RecorderController>();
    final entries = <_DeviceRecheckEntry>[];
    final seen = <int>{};
    for (final path in List<String>.of(controller.exportedPaths)) {
      final fileId = controller.fileIdFromPath(path);
      if (fileId == null || !seen.add(fileId)) continue;
      final status = controller.deviceDeleteStatusForFileId(fileId);
      if (status == null) continue;
      if (status.stage != DeviceDeleteStage.kept &&
          status.stage != DeviceDeleteStage.unknown) {
        continue;
      }
      final editable = ExportCatalog.editableLabelFromPath(path);
      final label = editable.isEmpty ? p.basename(path) : editable;
      entries.add(
        _DeviceRecheckEntry(fileId: fileId, label: label, status: status),
      );
    }
    await showDialog<void>(
      context: context,
      builder: (_) => _DeviceRecheckDialog(
        controller: controller,
        entries: entries,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.sm,
        children: [
          TextButton(
            key: const ValueKey('settings-self-test'),
            style: _rowActionStyle,
            onPressed: () => showSelfTestDialog(context),
            child: const Text('试音自检'),
          ),
          TextButton(
            key: const ValueKey('settings-export-diagnostics'),
            style: _rowActionStyle,
            onPressed: _exporting ? null : _exportDiagnostics,
            child: Text(_exporting ? '正在导出…' : '导出诊断包…'),
          ),
          TextButton(
            key: const ValueKey('settings-open-quarantine'),
            style: _rowActionStyle,
            onPressed: _openQuarantine,
            child: const Text('打开隔离目录'),
          ),
          TextButton(
            key: const ValueKey('settings-device-recheck'),
            style: _rowActionStyle,
            onPressed: _openDeviceRecheck,
            child: const Text('重新校验并删除设备副本'),
          ),
        ],
      ),
    );
  }
}

class _DeviceRecheckEntry {
  const _DeviceRecheckEntry({
    required this.fileId,
    required this.label,
    required this.status,
  });

  final int fileId;
  final String label;
  final DeviceDeleteStatus status;
}

String _deviceRecheckReasonText(DeviceDeleteReason? reason) {
  switch (reason) {
    case DeviceDeleteReason.localIncomplete:
      return '本地副本尚未确认完整';
    case DeviceDeleteReason.manifestPending:
      return '设备清单中尚未列出该设备副本';
    case DeviceDeleteReason.manifestStale:
      return '设备副本在结束录音后发生变化';
    case DeviceDeleteReason.deviceBusy:
      return '设备当前忙碌或在录音';
    case DeviceDeleteReason.awaitingConfirmation:
      return '设备尚未确认删除结果';
    case DeviceDeleteReason.pausedTake:
      return '本次录音包含暂停';
    case DeviceDeleteReason.interruptedTake:
      return '录音过程中连接中断';
    case DeviceDeleteReason.deviceKeyTake:
      return '不是由本 App 结束的录音';
    case DeviceDeleteReason.manifestMismatch:
      return '设备副本与本地副本不一致';
    case DeviceDeleteReason.ackRejected:
      return '设备拒绝了删除请求';
    case DeviceDeleteReason.stillPresent:
      return '设备上仍有该设备副本';
    case DeviceDeleteReason.supersededByNewTake:
      return '已开始新录音，上一条不再删除';
    case DeviceDeleteReason.fileIdReused:
      return '设备副本编号发生变化';
    case DeviceDeleteReason.autoDeleteDisabled:
      return '未开启「用完删除设备录音」';
    case DeviceDeleteReason.listTimeout:
      return '读取设备清单超时';
    case DeviceDeleteReason.disconnected:
      return '设备连接已断开';
    case DeviceDeleteReason.confirmed:
      return '删除未完成';
    case null:
      return '当前条件不满足';
  }
}

String _deviceRecheckStatusLabel(DeviceDeleteStatus status) {
  final local = status.localCopyConfirmed ? '本地副本已确认 · ' : '';
  return switch (status.stage) {
    DeviceDeleteStage.pending => status.localCopyConfirmed
        ? '本地实时副本已收全 · 设备副本待删除'
        : '设备副本待删除',
    DeviceDeleteStage.deleted => '$local设备副本已删除',
    DeviceDeleteStage.unknown => '删除状态未知 · 设备副本可能仍在',
    DeviceDeleteStage.kept => switch (status.reason) {
      DeviceDeleteReason.localIncomplete => '本地副本未确认 · 设备副本已保留',
      DeviceDeleteReason.manifestMismatch => '本地副本已确认 · 设备副本与本地不一致，已保留',
      DeviceDeleteReason.manifestStale => '设备副本在结束录音后发生变化 · 已保留',
      DeviceDeleteReason.pausedTake => '本次录音包含暂停 · 设备副本已保留',
      DeviceDeleteReason.interruptedTake => '录音过程中连接中断 · 设备副本已保留',
      DeviceDeleteReason.deviceKeyTake => '不是由本 App 结束的录音 · 设备副本已保留',
      DeviceDeleteReason.autoDeleteDisabled => '未开启用完删除 · 设备副本已保留',
      DeviceDeleteReason.ackRejected => '设备拒绝了删除请求 · 设备副本已保留',
      DeviceDeleteReason.stillPresent => '设备上仍有该设备副本 · 可重试删除',
      DeviceDeleteReason.supersededByNewTake => '已开始新录音 · 上一条设备副本已保留',
      DeviceDeleteReason.fileIdReused => '设备副本编号已变化 · 已保留',
      _ => '$local设备副本已保留',
    },
  };
}

const String _quarantineOpenFailureToast =
    '无法打开隔离目录。请稍后重试，或在 Finder 中查看导出目录下的 .quarantine 文件夹。';

const String _deviceRecheckUnavailableHint =
    '请先连接设备、开启「用完删除设备录音」，并等待录音、导出或清理结束后重试';

String _deviceRecheckResultText(DeviceDeleteRecheckResult result) {
  switch (result.outcome) {
    case DeviceDeleteRecheckOutcome.deleted:
      return '已删除设备副本';
    case DeviceDeleteRecheckOutcome.kept:
      return '保留：${_deviceRecheckReasonText(result.reason)}';
    case DeviceDeleteRecheckOutcome.unavailable:
      final reason = result.reason;
      if (reason != null) {
        return '不可用：${_deviceRecheckReasonText(reason)}。'
            '$_deviceRecheckUnavailableHint';
      }
      return '不可用：当前无法确认。$_deviceRecheckUnavailableHint';
  }
}

class _DeviceRecheckDialog extends StatefulWidget {
  const _DeviceRecheckDialog({
    required this.controller,
    required this.entries,
  });

  final RecorderController controller;
  final List<_DeviceRecheckEntry> entries;

  @override
  State<_DeviceRecheckDialog> createState() => _DeviceRecheckDialogState();
}

class _DeviceRecheckDialogState extends State<_DeviceRecheckDialog> {
  final Map<int, DeviceDeleteRecheckResult> _results = {};
  final Set<int> _running = {};

  bool _isDeleted(int fileId) =>
      _results[fileId]?.outcome == DeviceDeleteRecheckOutcome.deleted;

  Future<void> _confirmAndRun(int fileId) async {
    if (_running.contains(fileId) || _isDeleted(fileId)) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('确认删除设备副本？'),
        content: const Text(
          '只会在同一套完整性与设备清单校验通过时请求删除设备副本；'
          'Mac 本地副本会保留。此操作无法撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text(
              '确认删除',
              style: TextStyle(color: AppColors.danger),
            ),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _running.add(fileId));
    DeviceDeleteRecheckResult result;
    try {
      result = await widget.controller.recheckAndDeleteDeviceCopy(fileId);
    } catch (_) {
      result = const DeviceDeleteRecheckResult.unavailable();
    }
    if (!mounted) return;
    setState(() {
      _running.remove(fileId);
      _results[fileId] = result;
    });
  }

  @override
  Widget build(BuildContext context) {
    final entries = widget.entries;
    return AlertDialog(
      scrollable: true,
      title: const Text('重新校验并删除设备副本'),
      content: entries.isEmpty
          ? const Text(
              '没有可重新校验的设备副本。',
              key: ValueKey('device-recheck-empty'),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in entries) ...[
                  _buildEntry(entry),
                  if (entry != entries.last)
                    const SizedBox(height: AppSpacing.sm),
                ],
              ],
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    );
  }

  Widget _buildEntry(_DeviceRecheckEntry entry) {
    final result = _results[entry.fileId];
    final running = _running.contains(entry.fileId);
    final deleted = result?.outcome == DeviceDeleteRecheckOutcome.deleted;
    return Column(
      key: ValueKey('device-recheck-row-${entry.fileId}'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(entry.label, style: AppType.rowTitle),
                  if (result == null) ...[
                    const SizedBox(height: AppSpacing.xxs),
                    Text(
                      _deviceRecheckStatusLabel(entry.status),
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.3,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.sm),
            TextButton(
              key: ValueKey('device-recheck-run-${entry.fileId}'),
              style: _rowActionStyle,
              onPressed: (running || deleted)
                  ? null
                  : () => _confirmAndRun(entry.fileId),
              child: const Text('重新校验'),
            ),
          ],
        ),
        if (result != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              _deviceRecheckResultText(result),
              key: ValueKey('device-recheck-result-${entry.fileId}'),
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
                height: 1.3,
              ),
            ),
          ),
      ],
    );
  }
}

/// 「提醒」 group: the app's in-app alerts and sound preference.
class _NotificationsSection extends StatefulWidget {
  const _NotificationsSection();

  @override
  State<_NotificationsSection> createState() => _NotificationsSectionState();
}

enum _NotificationPref {
  master,
  recordingDisconnected,
  lowBattery,
  bridgeUnhealthy,
  transcriptionDone,
  inputGuardPaused,
  alertSound,
}

AppSettings _writeNotificationPref(
  AppSettings settings,
  _NotificationPref pref,
  bool value,
) {
  switch (pref) {
    case _NotificationPref.master:
      return settings.copyWith(systemNotificationsEnabled: value);
    case _NotificationPref.recordingDisconnected:
      return settings.copyWith(notifyRecordingDisconnected: value);
    case _NotificationPref.lowBattery:
      return settings.copyWith(notifyLowBattery: value);
    case _NotificationPref.bridgeUnhealthy:
      return settings.copyWith(notifyBridgeUnhealthy: value);
    case _NotificationPref.transcriptionDone:
      return settings.copyWith(notifyTranscriptionDone: value);
    case _NotificationPref.inputGuardPaused:
      return settings.copyWith(notifyInputGuardPaused: value);
    case _NotificationPref.alertSound:
      return settings.copyWith(alertSoundEnabled: value);
  }
}

class _NotificationsSectionState extends State<_NotificationsSection> {
  AppSettings? _settings;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      await SystemNotifications.instance.ensureLoaded();
    } catch (_) {
      // The switches still come from the persisted settings snapshot.
    }
    AppSettings settings;
    try {
      settings = await AppSettingsStore.load();
    } catch (_) {
      settings = const AppSettings();
    }
    if (!mounted) return;
    setState(() => _settings = settings);
  }

  Future<void> _toggle(_NotificationPref pref, bool next) async {
    final previous = _settings;
    if (previous == null || _saving) return;
    setState(() {
      _saving = true;
      _settings = _writeNotificationPref(previous, pref, next);
    });
    try {
      await AppSettingsStore.update(
        (current) => _writeNotificationPref(current, pref, next),
        strict: true,
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _settings = previous;
        _saving = false;
      });
      _showSettingsToast(context, '保存失败：无法写入设置');
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    if (settings == null) return const SizedBox.shrink();
    final master = settings.systemNotificationsEnabled;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSwitch(
          key: const ValueKey('settings-notify-master'),
          title: '启用提醒',
          subtitle: '总开关：关闭后不再显示应用内提醒与提示音；各类提醒保留各自设置。',
          value: master,
          onChanged: _saving
              ? null
              : (value) => _toggle(_NotificationPref.master, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-recording-disconnected'),
          title: '录音意外中断',
          subtitle: '设备连接中断、录音意外结束时提示。',
          value: settings.notifyRecordingDisconnected,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(
                  _NotificationPref.recordingDisconnected,
                  value,
                ),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-low-battery'),
          title: '设备电量低',
          subtitle: '设备电量不足、可能中断录音时提示。',
          value: settings.notifyLowBattery,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.lowBattery, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-bridge-unhealthy'),
          title: '桥接未就绪',
          subtitle: '虚拟麦克风暂时无法送出声音时提示。',
          value: settings.notifyBridgeUnhealthy,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.bridgeUnhealthy, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-transcription-done'),
          title: '后台转写完成',
          subtitle: '后台转写完成且超过 30 秒时提醒，避免打断当前操作。',
          value: settings.notifyTranscriptionDone,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.transcriptionDone, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-notify-input-guard-paused'),
          title: '自动切回暂停',
          subtitle: '「防止蓝牙耳机抢走麦克风」连续触发后暂停时提示。',
          value: settings.notifyInputGuardPaused,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.inputGuardPaused, value),
        ),
        const SizedBox(height: AppSpacing.sm),
        _SettingsSwitch(
          key: const ValueKey('settings-alert-sound'),
          title: '提示音',
          subtitle: '应用内提醒出现时播放系统提示音。',
          value: settings.alertSoundEnabled,
          onChanged: (_saving || !master)
              ? null
              : (value) => _toggle(_NotificationPref.alertSound, value),
        ),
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
  final _MaskableTextEditingController _apiKey =
      _MaskableTextEditingController();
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
  bool _apiKeyVisible = false;

  String _baselineUrl = '';
  String _baselineModel = '';
  String _baselineLanguage = '';
  AsrMode _baselineMode = AsrMode.auto;
  String _baselineChunk = '${AsrSettings.defaultChunkSeconds}';
  String _baselineTimeout = '${AsrSettings.defaultTimeoutMs}';

  bool get _isDirty {
    if (!_loaded) return false;
    return _baseUrl.text != _baselineUrl ||
        _model.text != _baselineModel ||
        _language.text != _baselineLanguage ||
        _mode != _baselineMode ||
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
    setState(() {
      _settings = settings;
      _baseUrl.text = settings.baseUrl;
      _model.text = settings.model;
      _language.text = settings.language;
      _chunkSeconds.text = '${settings.chunkSeconds}';
      _timeoutMs.text = '${settings.timeoutMs}';
      _mode = settings.mode;
      _baselineUrl = settings.baseUrl;
      _baselineModel = settings.model;
      _baselineLanguage = settings.language;
      _baselineMode = settings.mode;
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
      _mode = preset.mode;
      final language = preset.language;
      if (language != null) _language.text = language;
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
      mode: _mode,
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
      setState(() {
        _settings = result.settings;
        _baseUrl.text = result.settings.baseUrl;
        _model.text = result.settings.model;
        _language.text = result.settings.language;
        _chunkSeconds.text = '${result.settings.chunkSeconds}';
        _timeoutMs.text = '${result.settings.timeoutMs}';
        _mode = result.settings.mode;
        _baselineUrl = result.settings.baseUrl;
        _baselineModel = result.settings.model;
        _baselineLanguage = result.settings.language;
        _baselineMode = result.settings.mode;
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
                    '快速预设只填服务地址、模型与传输模式：地址不要带 /v1；'
                    'OpenAI 预设会清空语言，Groq 与本地预设保留你填写的语言。'
                    '其余字段仍可手动修改。',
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

/// The read-only identity rows added after 「目标设备」: Bluetooth link, driver
/// state and the current system default input.
///
/// 「是不是虚拟麦克风」 is decided only by [AudioInputStatus.isDefault] (the
/// native `AudioDeviceID` comparison). The display name is rendered but never
/// compared: the Bluetooth peripheral carries the same name, so a string check
/// would misreport it as the virtual microphone.
class _AudioInputRows extends StatefulWidget {
  const _AudioInputRows({
    required this.connected,
    required this.recording,
    required this.bound,
    required this.status,
    required this.onFixDefaultInput,
  });

  final bool connected;
  final bool recording;
  final bool bound;
  final AudioInputStatus status;
  final Future<bool> Function() onFixDefaultInput;

  @override
  State<_AudioInputRows> createState() => _AudioInputRowsState();
}

class _AudioInputRowsState extends State<_AudioInputRows> {
  bool _fixing = false;

  String get _bluetoothValue {
    if (widget.connected && widget.recording) return '已连接 · 录音中';
    if (widget.connected) return '已连接';
    if (widget.bound) return '已绑定，未连接';
    return '未连接';
  }

  String get _driverValue {
    final status = widget.status;
    if (!status.supported) return '未检测';
    if (!status.pluginInstalled) return '未安装';
    if (status.deviceId == null) return '已安装，设备不可用';
    return 'D3200Mic.driver 已安装';
  }

  String get _systemInputValue {
    final status = widget.status;
    if (!status.supported) return '未检测';
    if (status.isDefault == true) return virtualMicDeviceName;
    if (status.isDefault == false) {
      final name = status.defaultInputName;
      if (name == null) return '其他设备（不是 $virtualMicDeviceName）';
      return '$name（不是 $virtualMicDeviceName）';
    }
    return '无法读取系统默认输入';
  }

  Future<void> _fixDefaultInput() async {
    if (_fixing) return;
    setState(() => _fixing = true);
    var switched = false;
    try {
      switched = await widget.onFixDefaultInput();
    } catch (_) {
      switched = false;
    }
    if (!mounted) return;
    setState(() => _fixing = false);
    _showSettingsToast(
      context,
      switched
          ? '已设为默认输入：$virtualMicDeviceName'
          : '未能自动切换，已尝试打开系统设置；若系统设置未打开，请手动打开「系统设置 → 声音 → 输入」'
                '选择 $virtualMicDeviceName。',
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoRow(
          key: const ValueKey('settings-input-device'),
          label: '蓝牙设备',
          value: _bluetoothValue,
        ),
        const Divider(),
        InfoRow(
          key: const ValueKey('settings-input-driver'),
          label: '驱动',
          value: _driverValue,
        ),
        const Divider(),
        InfoRow(
          key: const ValueKey('settings-input-system'),
          label: '系统输入',
          value: _systemInputValue,
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            key: const ValueKey('settings-fix-default-input'),
            style: _rowActionStyle,
            onPressed: _fixing ? null : _fixDefaultInput,
            child: const Text('设为默认输入'),
          ),
        ),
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
