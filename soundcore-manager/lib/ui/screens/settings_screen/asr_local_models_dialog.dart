part of '../settings_screen.dart';

/// Modal dialog listing all curated local models with download, verify,
/// cancel, delete and selection actions. Lives outside the settings page so
/// the compact local panel stays only a few lines tall.
class _AsrLocalModelsDialog extends StatefulWidget {
  const _AsrLocalModelsDialog({
    required this.modelStore,
    required this.engineService,
    required this.currentModelId,
    required this.localEngineActive,
    required this.downloadSource,
    required this.savedMirror,
    required this.profileBusy,
    required this.validateMirrorUrl,
    required this.onDownloadSourceChanged,
    required this.onMirrorUrlChanged,
    required this.onSaveMirror,
    required this.onSelectModel,
    required this.onDownload,
    required this.onCancel,
    required this.onDelete,
  });

  final TranscriptionModelStore modelStore;
  final TranscriptionEngineService engineService;
  final String currentModelId;
  final bool localEngineActive;
  final TranscriptionModelDownloadSource downloadSource;
  final String savedMirror;
  final bool Function() profileBusy;
  final String? Function(String url) validateMirrorUrl;
  final Future<bool> Function(TranscriptionModelDownloadSource source)
  onDownloadSourceChanged;
  final ValueChanged<String> onMirrorUrlChanged;
  final Future<bool> Function(String url) onSaveMirror;
  final Future<bool> Function(TranscriptionModel model) onSelectModel;
  final Future<void> Function(
    TranscriptionModel model, {
    TranscriptionModelDownloadSource? downloadSource,
    String? mirrorUrl,
  })
  onDownload;
  final Future<void> Function(TranscriptionModel model) onCancel;
  final Future<void> Function(TranscriptionModel model) onDelete;

  @override
  State<_AsrLocalModelsDialog> createState() => _AsrLocalModelsDialogState();
}

class _AsrLocalModelsDialogState extends State<_AsrLocalModelsDialog> {
  TextStyle get _localModelMetaStyle =>
      AppType.meta.copyWith(color: context.appColors.textSecondary);

  late String _selectedModelId = widget.currentModelId;
  late TranscriptionModelDownloadSource _downloadSource = widget.downloadSource;
  late final TextEditingController _mirrorController = TextEditingController(
    text: widget.savedMirror,
  );
  String? _mirrorError;
  bool _savingMirror = false;
  bool _selecting = false;
  final Set<String> _startingDownload = <String>{};
  final Set<String> _cancelling = <String>{};
  final Set<String> _deleting = <String>{};

  @override
  void dispose() {
    _mirrorController.dispose();
    super.dispose();
  }

  Future<void> _changeDownloadSource(
    TranscriptionModelDownloadSource next,
  ) async {
    if (_selecting || _savingMirror || widget.profileBusy()) return;
    setState(() {
      _downloadSource = next;
      _mirrorError = null;
    });
    await widget.onDownloadSourceChanged(next);
  }

  Future<bool> _saveMirror() async {
    if (_selecting || _savingMirror || widget.profileBusy()) return false;
    final raw = _mirrorController.text.trim();
    final error = widget.validateMirrorUrl(raw);
    if (error != null) {
      setState(() => _mirrorError = error);
      return false;
    }
    setState(() {
      _mirrorError = null;
      _savingMirror = true;
    });
    var ok = false;
    try {
      widget.onMirrorUrlChanged(raw);
      ok = await widget.onSaveMirror(raw);
    } finally {
      if (mounted) setState(() => _savingMirror = false);
    }
    if (!mounted) return false;
    if (ok) {
      _mirrorController.text = raw;
      setState(() => _mirrorError = null);
    }
    return ok;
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

  Widget _localBadge(String label, {Key? key, Color? color, Color? fill}) {
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.xxs,
      ),
      decoration: BoxDecoration(
        color: fill ?? context.appColors.surfaceAlt,
        borderRadius: AppRadius.chipBorder,
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color ?? context.appColors.textSecondary,
          fontSize: 11,
          height: 1.3,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  Future<void> _selectModel(TranscriptionModel model) async {
    if (_selecting || widget.profileBusy()) return;
    setState(() => _selecting = true);
    var ok = false;
    try {
      ok = await widget.onSelectModel(model);
    } finally {
      if (mounted) setState(() => _selecting = false);
    }
    if (!mounted || !ok) return;
    setState(() => _selectedModelId = model.id);
  }

  Future<void> _startDownload(TranscriptionModel model) async {
    if (_startingDownload.contains(model.id)) return;
    String? mirror;
    if (_downloadSource == TranscriptionModelDownloadSource.customMirror) {
      final raw = _mirrorController.text.trim();
      final error = widget.validateMirrorUrl(raw);
      if (error != null) {
        setState(() => _mirrorError = error);
        return;
      }
      setState(() => _mirrorError = null);
      widget.onMirrorUrlChanged(raw);
      mirror = raw;
    }
    setState(() => _startingDownload.add(model.id));
    try {
      await widget.onDownload(
        model,
        downloadSource: _downloadSource,
        mirrorUrl: mirror,
      );
    } finally {
      if (mounted) setState(() => _startingDownload.remove(model.id));
    }
  }

  Future<void> _cancelDownload(TranscriptionModel model) async {
    if (_cancelling.contains(model.id)) return;
    setState(() => _cancelling.add(model.id));
    try {
      await widget.onCancel(model);
    } finally {
      if (mounted) setState(() => _cancelling.remove(model.id));
    }
  }

  Future<void> _deleteModel(TranscriptionModel model) async {
    if (_deleting.contains(model.id)) return;
    setState(() => _deleting.add(model.id));
    try {
      await widget.onDelete(model);
    } finally {
      if (mounted) setState(() => _deleting.remove(model.id));
    }
  }

  Widget _buildLocalModelCard(
    TranscriptionModel model,
    TranscriptionModelState state,
    AppLocalizations l,
  ) {
    final isCurrent = _selectedModelId == model.id;
    final isActiveCurrent = isCurrent && widget.localEngineActive;
    final status = state.status;
    final activeTransfer =
        status == TranscriptionModelStatus.downloading ||
        status == TranscriptionModelStatus.verifying;
    final deleting = _deleting.contains(model.id);
    final starting = _startingDownload.contains(model.id);
    final cancelling = _cancelling.contains(model.id);
    final percent = _localModelPercent(model, state);
    final statusLabel = _localStatusLabel(model, state, l);
    final statusColor = switch (status) {
      TranscriptionModelStatus.ready => context.appColors.success,
      TranscriptionModelStatus.failed => context.appColors.danger,
      TranscriptionModelStatus.verifying => context.appColors.warning,
      _ => context.appColors.textSecondary,
    };
    final canDownload =
        !deleting &&
        !starting &&
        (status == TranscriptionModelStatus.notDownloaded ||
            status == TranscriptionModelStatus.failed);
    final canResume = canDownload && state.downloadedBytes > 0;
    final showDownload = canDownload && !canResume;
    final mirror = _downloadSource == TranscriptionModelDownloadSource.customMirror
        ? _mirrorController.text.trim()
        : '';
    final channelsText = _localModelChannelsText(
      model,
      downloadSource: _downloadSource,
      preferModelScope: AppL10n.isZh,
    );
    final tierLabel = _localModelTierLabel(model.tier, l);
    final primaryFile = _localModelPrimaryFile(model);
    final checksumPrefix = primaryFile.sha256;
    final checksumTooltip = model.files
        .map((file) => '${file.path}  ${file.sha256}')
        .join('\n');
    final profileBusy = widget.profileBusy() || _selecting;
    return Container(
      key: ValueKey('settings-asr-local-model-${model.id}'),
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: context.appColors.border)),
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
                style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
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
                  color: context.appColors.accent,
                  fill: context.appColors.accentSoft,
                ),
              if (isActiveCurrent)
                _localBadge(
                  l.settingsAsrLocalCurrentBadge,
                  key: ValueKey('settings-asr-local-current-${model.id}'),
                  color: context.appColors.accent,
                  fill: context.appColors.accentSoft,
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
              if (channelsText.isNotEmpty)
                Tooltip(
                  message: _localModelSourceTooltip(model),
                  child: Text(
                    l.settingsAsrLocalChannelsLine(channelsText),
                    key: ValueKey('settings-asr-local-channels-${model.id}'),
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
              style: TextStyle(
                color: context.appColors.danger,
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
                  onPressed: deleting ? null : () => _startDownload(model),
                  child: Text(l.settingsAsrLocalActionDownload),
                ),
              if (canResume)
                OutlinedButton(
                  key: ValueKey('settings-asr-local-resume-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: deleting ? null : () => _startDownload(model),
                  child: Text(l.settingsAsrLocalActionResume),
                ),
              if (activeTransfer)
                TextButton(
                  key: ValueKey('settings-asr-local-cancel-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: cancelling ? null : () => _cancelDownload(model),
                  child: Text(l.commonCancel),
                ),
              if (!activeTransfer &&
                  !deleting &&
                  !starting &&
                  (status == TranscriptionModelStatus.ready ||
                      status == TranscriptionModelStatus.failed ||
                      state.downloadedBytes > 0))
                TextButton(
                  key: ValueKey('settings-asr-local-delete-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: () => _deleteModel(model),
                  child: Text(l.settingsAsrLocalActionDelete),
                ),
              if (!isActiveCurrent && status != TranscriptionModelStatus.ready)
                Tooltip(
                  message: l.settingsAsrLocalDownloadFirstTooltip,
                  child: TextButton(
                    key: ValueKey('settings-asr-local-select-${model.id}'),
                    style: _localModelActionStyle,
                    onPressed: null,
                    child: Text(l.settingsAsrLocalActionSetActive),
                  ),
                )
              else
                TextButton(
                  key: ValueKey('settings-asr-local-select-${model.id}'),
                  style: _localModelActionStyle,
                  onPressed: (profileBusy || deleting || isActiveCurrent)
                      ? null
                      : () => _selectModel(model),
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

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final screenHeight = MediaQuery.sizeOf(context).height;
    return Dialog(
      key: const ValueKey('settings-asr-local-models-dialog'),
      insetPadding: const EdgeInsets.all(AppSpacing.lg),
      constraints: const BoxConstraints(minWidth: 280, maxWidth: 640),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 640,
          maxHeight: screenHeight * 0.84,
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
                      l.settingsAsrManageModelsTitle,
                      style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
                    ),
                  ),
                  IconButton(
                    key: const ValueKey('settings-asr-local-models-close'),
                    tooltip: l.commonClose,
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Flexible(
              child: ListenableBuilder(
                listenable: widget.modelStore,
                builder: (context, _) {
                  return SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg,
                      0,
                      AppSpacing.lg,
                      AppSpacing.md,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(top: AppSpacing.xs),
                          child: Text(
                            l.settingsAsrLocalPrivacyNote,
                            key: const ValueKey(
                              'settings-asr-local-privacy-note',
                            ),
                            style: TextStyle(
                              color: context.appColors.textMuted,
                              fontSize: 11,
                              height: 1.3,
                            ),
                          ),
                        ),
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
                            child:
                                DropdownButton<
                                  TranscriptionModelDownloadSource
                                >(
                                  key: const ValueKey(
                                    'settings-asr-local-models-download-source',
                                  ),
                                  value: _downloadSource,
                                  isExpanded: true,
                                  isDense: true,
                                  items: [
                                    for (final source
                                        in TranscriptionModelDownloadSource
                                            .values)
                                      DropdownMenuItem<
                                        TranscriptionModelDownloadSource
                                      >(
                                        value: source,
                                        child: Text(
                                          _localDownloadSourceLabel(source, l),
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                  ],
                                  onChanged: (widget.profileBusy() || _selecting)
                                      ? null
                                      : (next) {
                                          if (next == null ||
                                              next == _downloadSource) {
                                            return;
                                          }
                                          unawaited(
                                            _changeDownloadSource(next),
                                          );
                                        },
                                ),
                          ),
                        ),
                        if (_downloadSource ==
                            TranscriptionModelDownloadSource.customMirror) ...[
                          const SizedBox(height: AppSpacing.xs),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(
                                child: _AsrField(
                                  key: const ValueKey(
                                    'settings-asr-local-models-mirror-url',
                                  ),
                                  controller: _mirrorController,
                                  label: l.settingsAsrLocalMirrorLabel,
                                  hint: l.settingsAsrLocalMirrorHint,
                                  errorText: _mirrorError,
                                  onChanged: (value) {
                                    widget.onMirrorUrlChanged(value);
                                    setState(() {
                                      if (_mirrorError != null) {
                                        _mirrorError = null;
                                      }
                                    });
                                  },
                                ),
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              OutlinedButton(
                                key: const ValueKey(
                                  'settings-asr-local-models-save-mirror',
                                ),
                                style: const ButtonStyle(
                                  minimumSize: WidgetStatePropertyAll(
                                    Size(0, AppLayout.controlMd),
                                  ),
                                ),
                                onPressed:
                                    (widget.profileBusy() ||
                                        _selecting ||
                                        _savingMirror)
                                    ? null
                                    : _saveMirror,
                                child: Text(l.settingsAsrLocalSaveSettings),
                              ),
                            ],
                          ),
                        ],
                        const SizedBox(height: AppSpacing.xs),
                        for (final model in TranscriptionModelCatalog.models)
                          _buildLocalModelCard(
                            model,
                            widget.modelStore.stateOf(model),
                            l,
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.sm,
              ),
              child: Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const ValueKey('settings-asr-local-models-done'),
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(l.commonClose),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
