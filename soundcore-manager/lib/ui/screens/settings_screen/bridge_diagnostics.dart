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
        _toast(context, context.l10n.bridgeLogOpenFailed);
      }
    } catch (_) {
      if (context.mounted) _toast(context, context.l10n.bridgeLogOpenFailed);
    }
  }

  Future<void> _copy(BuildContext context) async {
    try {
      final text = await readBridgeLogTail(_file);
      if (!context.mounted) return;
      if (text.isEmpty) {
        _toast(context, context.l10n.bridgeLogEmpty);
        return;
      }
      final redacted = redactDiagnosticsText(
        text,
        homeDirectory: Platform.environment['HOME'] ?? '',
        l10n: context.l10n,
      ).text;
      await Clipboard.setData(ClipboardData(text: redacted));
      if (context.mounted) {
        _toast(context, context.l10n.bridgeLogCopiedTail(bridgeLogTailLines));
      }
    } catch (_) {
      if (context.mounted) _toast(context, context.l10n.bridgeLogReadFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<BridgeHealth>(
      valueListenable: _health,
      builder: (context, _, _) {
        final l = context.l10n;
        final exists = _file.existsSync();
        final title = Text(l.bridgeLogTitle, style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary));
        final subtitle = Text(
          exists ? l.bridgeLogSubtitleExists : l.bridgeLogSubtitleMissing,
          style: TextStyle(
            color: context.appColors.textMuted,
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
              child: Text(l.bridgeLogCopyTail),
            ),
            TextButton(
              key: const ValueKey('settings-bridge-log-open'),
              style: _rowActionStyle,
              onPressed: exists ? () => _open(context) : null,
              child: Text(l.bridgeLogOpen),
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
      _showSettingsToast(context, context.l10n.settingsSaveWriteFailed);
      return;
    }
    if (!mounted) return;
    setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final value = _value;
    if (value == null) return const SizedBox.shrink();
    final l = context.l10n;
    return _SettingsSwitch(
      key: const ValueKey('settings-monitor-idle-sleep'),
      title: l.bridgeMonitorIdleSleepTitle,
      subtitle: l.bridgeMonitorIdleSleepSubtitle,
      value: value,
      onChanged: _saving ? null : _toggle,
    );
  }
}

/// 本地存储 group: local recordings folder and quarantine folder actions.
class _StorageLocationsSection extends StatefulWidget {
  const _StorageLocationsSection({
    this.exportsDirectory,
    this.quarantineDirectory,
    this.openDirectoryPath,
  });

  final Future<Directory> Function()? exportsDirectory;
  final Future<Directory> Function()? quarantineDirectory;
  final Future<bool> Function(String path)? openDirectoryPath;

  @override
  State<_StorageLocationsSection> createState() =>
      _StorageLocationsSectionState();
}

class _StorageLocationsSectionState extends State<_StorageLocationsSection> {
  bool _busy = false;

  Future<Directory> _defaultExportsDirectory() =>
      AppPaths.exportsDirectory();

  Future<Directory> _defaultQuarantineDirectory() async {
    final exports = await AppPaths.exportsDirectory();
    return Directory(p.join(exports.path, '.quarantine'));
  }

  Future<bool> _defaultOpenDirectory(String path) async {
    final result = await Process.run('open', [path]);
    return result.exitCode == 0;
  }

  Future<void> _openExports() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final resolve = widget.exportsDirectory ?? _defaultExportsDirectory;
      final directory = await resolve();
      if (!mounted) return;
      if (!directory.existsSync()) {
        _showSettingsToast(context, context.l10n.settingsExportsMissing);
        return;
      }
      final open = widget.openDirectoryPath ?? _defaultOpenDirectory;
      final opened = await open(directory.path);
      if (!mounted) return;
      if (!opened) {
        _showSettingsToast(context, context.l10n.settingsExportsOpenFailed);
      }
    } catch (_) {
      if (mounted) {
        _showSettingsToast(context, context.l10n.settingsExportsOpenFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openQuarantine() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final resolve = widget.quarantineDirectory ?? _defaultQuarantineDirectory;
      final directory = await resolve();
      if (!mounted) return;
      if (!directory.existsSync()) {
        _showSettingsToast(context, context.l10n.settingsQuarantineMissing);
        return;
      }
      final open = widget.openDirectoryPath ?? _defaultOpenDirectory;
      final opened = await open(directory.path);
      if (!mounted) return;
      if (!opened) {
        _showSettingsToast(context, context.l10n.settingsQuarantineOpenFailed);
      }
    } catch (_) {
      if (mounted) {
        _showSettingsToast(context, context.l10n.settingsQuarantineOpenFailed);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l.settingsLocalStorageTitle,
          style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          l.settingsLocalStorageSubtitle,
          style: AppType.secondary.copyWith(
            color: context.appColors.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.sm),
        Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: [
            TextButton(
              key: const ValueKey('settings-open-exports-directory'),
              style: _rowActionStyle,
              onPressed: _busy ? null : _openExports,
              child: Text(l.settingsOpenExportsAction),
            ),
            TextButton(
              key: const ValueKey('settings-open-quarantine'),
              style: _rowActionStyle,
              onPressed: _busy ? null : _openQuarantine,
              child: Text(l.settingsOpenQuarantineAction),
            ),
          ],
        ),
      ],
    );
  }
}

/// 诊断 group's action row: diagnostics export and the device-copy recheck
/// dialog.
class _DiagnosticsActions extends StatefulWidget {
  const _DiagnosticsActions({
    this.pickDiagnosticsDirectory,
    this.exportDiagnosticsBundle,
  });

  final Future<String?> Function()? pickDiagnosticsDirectory;
  final Future<DiagnosticsExportResult> Function(String destinationPath)?
  exportDiagnosticsBundle;

  @override
  State<_DiagnosticsActions> createState() => _DiagnosticsActionsState();
}

class _DiagnosticsActionsState extends State<_DiagnosticsActions> {
  bool _exporting = false;

  Future<String?> _defaultPickDirectory() {
    return getDirectoryPath(
      confirmButtonText: context.l10n.librarySave,
      canCreateDirectories: true,
    );
  }

  Future<DiagnosticsExportResult> _defaultExport(String destinationPath) {
    return DiagnosticsExporter.instance.exportBundle(
      destinationPath: destinationPath,
    );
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
        context.l10n.settingsDiagnosticsExportSuccess(
          p.basename(result.path),
          result.bytes,
        ),
      );
    } catch (_) {
      if (mounted) {
        _showSettingsToast(
          context,
          context.l10n.settingsDiagnosticsExportFailed,
        );
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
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
    final l = context.l10n;
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.sm),
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.sm,
        children: [
          TextButton(
            key: const ValueKey('settings-export-diagnostics'),
            style: _rowActionStyle,
            onPressed: _exporting ? null : _exportDiagnostics,
            child: Text(
              _exporting
                  ? l.wifiSheetTitleTransferring
                  : l.settingsDiagnosticsExportAction,
            ),
          ),
          TextButton(
            key: const ValueKey('settings-device-recheck'),
            style: _rowActionStyle,
            onPressed: _openDeviceRecheck,
            child: Text(l.settingsDeviceRecheckAction),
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

String _deviceRecheckReasonText(
  DeviceDeleteReason? reason,
  AppLocalizations l,
) {
  switch (reason) {
    case DeviceDeleteReason.localIncomplete:
      return l.settingsDeviceRecheckReasonLocalIncomplete;
    case DeviceDeleteReason.manifestPending:
      return l.settingsDeviceRecheckReasonManifestPending;
    case DeviceDeleteReason.manifestStale:
      return l.settingsDeviceRecheckReasonManifestStale;
    case DeviceDeleteReason.deviceBusy:
      return l.settingsDeviceRecheckReasonDeviceBusy;
    case DeviceDeleteReason.awaitingConfirmation:
      return l.settingsDeviceRecheckReasonAwaitingConfirmation;
    case DeviceDeleteReason.pausedTake:
      return l.settingsDeviceRecheckReasonPausedTake;
    case DeviceDeleteReason.interruptedTake:
      return l.settingsDeviceRecheckReasonInterruptedTake;
    case DeviceDeleteReason.deviceKeyTake:
      return l.settingsDeviceRecheckReasonDeviceKeyTake;
    case DeviceDeleteReason.manifestMismatch:
      return l.settingsDeviceRecheckReasonManifestMismatch;
    case DeviceDeleteReason.ackRejected:
      return l.settingsDeviceRecheckReasonAckRejected;
    case DeviceDeleteReason.stillPresent:
      return l.settingsDeviceRecheckReasonStillPresent;
    case DeviceDeleteReason.supersededByNewTake:
      return l.settingsDeviceRecheckReasonSupersededByNewTake;
    case DeviceDeleteReason.fileIdReused:
      return l.settingsDeviceRecheckReasonFileIdReused;
    case DeviceDeleteReason.autoDeleteDisabled:
      return l.settingsDeviceRecheckReasonAutoDeleteDisabled;
    case DeviceDeleteReason.listTimeout:
      return l.settingsDeviceRecheckReasonListTimeout;
    case DeviceDeleteReason.disconnected:
      return l.settingsDeviceRecheckReasonDisconnected;
    case DeviceDeleteReason.confirmed:
      return l.settingsDeviceRecheckReasonConfirmed;
    case null:
      return l.settingsDeviceRecheckReasonUnknown;
  }
}

String _deviceRecheckStatusLabel(
  DeviceDeleteStatus status,
  AppLocalizations l,
) {
  final localCopyConfirmed = status.localCopyConfirmed;
  return switch (status.stage) {
    DeviceDeleteStage.pending => localCopyConfirmed
        ? l.settingsDeviceRecheckStatusPendingLocalConfirmed
        : l.settingsDeviceRecheckStatusPending,
    DeviceDeleteStage.deleted => localCopyConfirmed
        ? l.settingsDeviceRecheckStatusDeletedLocalConfirmed
        : l.settingsDeviceRecheckStatusDeleted,
    DeviceDeleteStage.unknown => l.settingsDeviceRecheckStatusUnknown,
    DeviceDeleteStage.kept => switch (status.reason) {
      DeviceDeleteReason.localIncomplete =>
        l.settingsDeviceRecheckStatusKeptLocalIncomplete,
      DeviceDeleteReason.manifestMismatch =>
        l.settingsDeviceRecheckStatusKeptManifestMismatch,
      DeviceDeleteReason.manifestStale =>
        l.settingsDeviceRecheckStatusKeptManifestStale,
      DeviceDeleteReason.pausedTake =>
        l.settingsDeviceRecheckStatusKeptPausedTake,
      DeviceDeleteReason.interruptedTake =>
        l.settingsDeviceRecheckStatusKeptInterruptedTake,
      DeviceDeleteReason.deviceKeyTake =>
        l.settingsDeviceRecheckStatusKeptDeviceKeyTake,
      DeviceDeleteReason.autoDeleteDisabled =>
        l.settingsDeviceRecheckStatusKeptAutoDeleteDisabled,
      DeviceDeleteReason.ackRejected =>
        l.settingsDeviceRecheckStatusKeptAckRejected,
      DeviceDeleteReason.stillPresent =>
        l.settingsDeviceRecheckStatusKeptStillPresent,
      DeviceDeleteReason.supersededByNewTake =>
        l.settingsDeviceRecheckStatusKeptSuperseded,
      DeviceDeleteReason.fileIdReused =>
        l.settingsDeviceRecheckStatusKeptFileIdReused,
      _ => localCopyConfirmed
          ? l.settingsDeviceRecheckStatusKeptLocalConfirmed
          : l.settingsDeviceRecheckStatusKept,
    },
  };
}

String _deviceRecheckResultText(
  DeviceDeleteRecheckResult result,
  AppLocalizations l,
) {
  switch (result.outcome) {
    case DeviceDeleteRecheckOutcome.deleted:
      return l.settingsDeviceRecheckResultDeleted;
    case DeviceDeleteRecheckOutcome.kept:
      return l.settingsDeviceRecheckKept(
        _deviceRecheckReasonText(result.reason, l),
      );
    case DeviceDeleteRecheckOutcome.unavailable:
      final reason = result.reason;
      final hint = l.settingsDeviceRecheckUnavailableHint;
      if (reason != null) {
        return l.settingsDeviceRecheckUnavailableWithReason(
          _deviceRecheckReasonText(reason, l),
          hint,
        );
      }
      return l.settingsDeviceRecheckUnavailable(hint);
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
      builder: (dialogContext) {
        final l = dialogContext.l10n;
        return AlertDialog(
          scrollable: true,
          title: Text(l.settingsDeviceRecheckConfirmTitle),
          content: Text(l.settingsDeviceRecheckConfirmBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l.commonCancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(
                l.settingsDeviceRecheckConfirmDelete,
                style: TextStyle(color: context.appColors.danger),
              ),
            ),
          ],
        );
      },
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
    final l = context.l10n;
    final entries = widget.entries;
    return AlertDialog(
      scrollable: true,
      title: Text(l.settingsDeviceRecheckAction),
      content: entries.isEmpty
          ? Text(
              l.settingsDeviceRecheckEmpty,
              key: const ValueKey('device-recheck-empty'),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final entry in entries) ...[
                  _buildEntry(entry, l),
                  if (entry != entries.last)
                    const SizedBox(height: AppSpacing.sm),
                ],
              ],
            ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.commonClose),
        ),
      ],
    );
  }

  Widget _buildEntry(_DeviceRecheckEntry entry, AppLocalizations l) {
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
                  Text(entry.label, style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary)),
                  if (result == null) ...[
                    const SizedBox(height: AppSpacing.xxs),
                    Text(
                      _deviceRecheckStatusLabel(entry.status, l),
                      style: TextStyle(
                        color: context.appColors.textSecondary,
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
              child: Text(l.settingsDeviceRecheckRun),
            ),
          ],
        ),
        if (result != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              _deviceRecheckResultText(result, l),
              key: ValueKey('device-recheck-result-${entry.fileId}'),
              style: TextStyle(
                color: context.appColors.textSecondary,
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
    final color = failed ? context.appColors.danger : context.appColors.warning;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InfoRow(
          key: const ValueKey('settings-bridge-status'),
          label: context.l10n.bridgeStatusLabel,
          value: health.label,
        ),
        if (explain) ...[
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Text(
              health.axisSummary,
              key: const ValueKey('settings-bridge-axes'),
              style: TextStyle(
                color: context.appColors.textSecondary,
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
