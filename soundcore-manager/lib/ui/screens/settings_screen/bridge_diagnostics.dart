part of '../settings_screen.dart';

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
