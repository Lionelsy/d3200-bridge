part of '../files_screen.dart';

/// Decorative audio glyph. The containing row owns the accessible label.
class _AudioTileIcon extends StatelessWidget {
  const _AudioTileIcon({required this.selected, required this.identity});

  final bool selected;
  final String identity;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Container(
      width: AppLayout.audioIconSize,
      height: AppLayout.audioIconSize,
      decoration: BoxDecoration(
        color: selected ? colors.segmentThumb : colors.surface,
        borderRadius: AppRadius.controlBorder,
      ),
      child: Center(
        child: CustomPaint(
          key: ValueKey('audio-wave-$identity'),
          size: const Size(27, 26),
          painter: AudioWavePainter(
            AudioEnvelope(identity, count: 10),
            idle: selected ? colors.accent : colors.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// Leave room for a long name and keep the clock at the trailing edge.
/// The row remains readable at large text scales and in selection mode.
class _AudioTitle extends StatelessWidget {
  const _AudioTitle({
    required this.name,
    required this.duration,
    required this.lines,
  });
  final String name;
  final String duration;
  final int lines;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return LayoutBuilder(
      builder: (context, constraints) {
        final title = Tooltip(
          message: name,
          triggerMode: TooltipTriggerMode.manual,
          excludeFromSemantics: true,
          child: Text(
            name,
            maxLines: lines,
            overflow: TextOverflow.ellipsis,
            style: AppType.rowTitle.copyWith(color: colors.textPrimary),
          ),
        );
        final clock = Text(
          duration,
          textAlign: TextAlign.end,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: AppType.meta.copyWith(color: colors.textSecondary),
        );
        if (MediaQuery.textScalerOf(context).scale(1) >= 1.3 &&
            constraints.maxWidth <
                MediaQuery.textScalerOf(context).scale(100)) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [title, clock],
          );
        }
        return Row(
          children: [
            Expanded(child: title),
            const SizedBox(width: AppSpacing.xs),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth * .48),
              child: clock,
            ),
          ],
        );
      },
    );
  }
}

class _LocalExportCard extends StatelessWidget {
  const _LocalExportCard({
    required this.path,
    this.selecting = false,
    this.selected = false,
    this.current = false,
    this.onSelect,
    this.onSelectRow,
    this.onSelected,
    this.onLongPress,
    this.onRename,
    this.onTranscribe,
    this.onCancelTranscribe,
    this.onShare,
    this.onDelete,
    this.onRevealInFinder,
  });

  final String path;
  final bool selecting;
  final bool selected;

  /// This row owns the detail pane (workbench). Shown only outside selection
  /// mode; it never changes the checkbox value.
  final bool current;

  final ValueChanged<RecordingReference>? onSelect;

  /// Context-menu「选择」: enter selection mode with this row checked.
  final VoidCallback? onSelectRow;
  final VoidCallback? onSelected;
  final VoidCallback? onLongPress;

  /// Context-menu actions. Null closes the entry while the tab is busy; an
  /// audio-locked row additionally disables every mutation locally.
  final VoidCallback? onRename;

  /// Local-file transcription. Null = not available (tab busy, or nothing to
  /// transcribe); the menu also hides the entry entirely when ASR is not
  /// configured.
  final VoidCallback? onTranscribe;

  /// Cancels the running transcription for this row. Null = no job.
  final VoidCallback? onCancelTranscribe;

  final ValueChanged<Rect?>? onShare;
  final VoidCallback? onDelete;

  /// Optional test seam for「在 Finder 中显示」; null keeps `open -R`.
  final Future<void> Function(String path)? onRevealInFinder;

  Rect? _rowRect(BuildContext context) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return null;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  /// Plays this local file from the context menu.
  ///
  /// Mirrors [InlinePlayer]'s failure reporting: the controller clears
  /// `playingPath` on missing/empty files, so show the new error rather than
  /// leaving the user with a menu that appeared to do nothing.
  Future<void> _play(BuildContext context) async {
    final controller = context.read<RecorderController>();
    final before = controller.errorMessage;
    await controller.playExported(
      path,
      fileId: controller.fileIdFromPath(path),
    );
    if (!context.mounted) return;
    final error = controller.errorMessage;
    if (error == null || error == before) return;
    if (controller.playingPath == path && controller.isPlaying) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
  }

  static Future<void> _revealInFinder(String path) async {
    if (!Platform.isMacOS) return;
    try {
      await Process.run('open', ['-R', path]);
    } on ProcessException {
      // The row can disappear between the menu opening and the action; there
      // is nothing useful to show for a failed Finder reveal.
    }
  }

  /// macOS secondary-click (right-click or Control-click) menu.
  ///
  /// Opening the menu never changes selection: no toggle callback is invoked
  /// here, and every action is deliberately scoped to this row.
  Future<void> _showContextMenu(
    BuildContext context,
    Offset globalPosition,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final controller = context.read<RecorderController>();
    final l = context.l10n;
    final reference = RecordingReference(
      fileId: controller.fileIdFromPath(path),
      path: path,
    );
    final origin = _rowRect(context);
    final locked = controller.recordingView(reference).audioLocked;
    final encryptedRaw = ExportCatalog.isEncryptedRawPath(path);
    final job = controller.localTranscriptionFor(path);
    final hasTranscript = controller
        .recordingView(reference)
        .text
        .trim()
        .isNotEmpty;
    final action = await showMenu<_LocalRowAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(globalPosition, globalPosition),
        Offset.zero & overlay.size,
      ),
      items: [
        _rowMenuItem(
          context: context,
          key: ValueKey('local-row-menu-$path-select'),
          value: _LocalRowAction.select,
          label: l.librarySelect,
          enabled: !locked && onSelectRow != null,
        ),
        _rowMenuItem(
          context: context,
          key: ValueKey('local-row-menu-$path-play'),
          value: _LocalRowAction.play,
          label: l.libraryPlay,
          enabled: !locked && !encryptedRaw,
          hint: encryptedRaw ? l.recordingRowNotDecrypted : null,
        ),
        _rowMenuItem(
          context: context,
          key: ValueKey('local-row-menu-$path-rename'),
          value: _LocalRowAction.rename,
          label: l.libraryRenameMenu,
          enabled: !locked && onRename != null,
        ),
        // A running job swaps the entry for its cancel action; with no job the
        // transcription entry only exists when ASR is configured (owner
        // decision: hidden, not rendered-disabled).
        if (job != null)
          _rowMenuItem(
            context: context,
            key: ValueKey('local-row-menu-$path-cancel-transcribe'),
            value: _LocalRowAction.cancelTranscribe,
            label: l.libraryCancelTranscribe,
            enabled: !job.cancelling && onCancelTranscribe != null,
          )
        else if (controller.asrConfigured)
          _rowMenuItem(
            context: context,
            key: ValueKey('local-row-menu-$path-transcribe'),
            value: _LocalRowAction.transcribe,
            label: hasTranscript ? l.libraryRetranscribe : l.libraryTranscribe,
            enabled: !locked && !encryptedRaw && onTranscribe != null,
            hint: encryptedRaw ? l.libraryEncryptedCannotTranscribe : null,
          ),
        if (Platform.isMacOS)
          _rowMenuItem(
            context: context,
            key: ValueKey('local-row-menu-$path-reveal'),
            value: _LocalRowAction.reveal,
            label: l.libraryRevealInFinder,
            enabled: true,
          ),
        _rowMenuItem(
          context: context,
          key: ValueKey('local-row-menu-$path-share'),
          value: _LocalRowAction.share,
          label: l.libraryShareMenu,
          enabled: !locked && onShare != null,
        ),
        _rowMenuItem(
          context: context,
          key: ValueKey('local-row-menu-$path-delete'),
          value: _LocalRowAction.delete,
          label: l.libraryDeleteMenu,
          enabled: !locked && onDelete != null,
        ),
      ],
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case _LocalRowAction.select:
        onSelectRow?.call();
      case _LocalRowAction.play:
        await _play(context);
      case _LocalRowAction.rename:
        onRename?.call();
      case _LocalRowAction.transcribe:
        onTranscribe?.call();
      case _LocalRowAction.cancelTranscribe:
        onCancelTranscribe?.call();
      case _LocalRowAction.reveal:
        await (onRevealInFinder ?? _revealInFinder)(path);
      case _LocalRowAction.share:
        onShare?.call(origin);
      case _LocalRowAction.delete:
        onDelete?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final l = context.l10n;
    final reference = RecordingReference(
      fileId: c.fileIdFromPath(path),
      path: path,
    );
    final recording = c.recordingView(reference);
    // recording.text is already normalized by transcriptForPath; normalizing
    // the whole transcript again here only fed a 2-line preview.
    final text = recording.text;
    final encryptedRaw = ExportCatalog.isEncryptedRawPath(path);
    final duration = FilesBody.formatDuration(c.localDurationForPath(path));
    // The unresolved take is scoped to its own row: after a drop the device
    // may still be recording the take this mirror belongs to, so that row must
    // not look like a finished recording. Other historical rows stay normal.
    final unknownHere = c.deviceTakeMayBeOpenFor(reference);
    // Live/paused/finalizing rows come from the shared take-state helper; a
    // locked row without a session (legacy realtime lock) still reads as
    // 「正在保存」 rather than pretending it has nothing in flight.
    final status =
        recordingRowStatus(
          recording,
          hasTranscript: text.isNotEmpty,
          unknown: unknownHere,
          encryptedRaw: encryptedRaw,
          l10n: l,
        ) ??
        (recording.audioLocked ? l.commonSaving : null);
    // Recording date next to the duration/status. Only named files get it: an
    // unnamed row's title already is the recording time.
    final recordedAt =
        reference.fileId == null ||
            ExportCatalog.editableLabelFromPath(path).isEmpty
        ? null
        : DateTime.fromMillisecondsSinceEpoch(reference.fileId! * 1000);
    final dateText = recordedAt == null
        ? null
        : recordedAt.year == DateTime.now().year
        ? '${_two(recordedAt.month)}-${_two(recordedAt.day)} '
              '${_two(recordedAt.hour)}:${_two(recordedAt.minute)}'
        : '${recordedAt.year}-${_two(recordedAt.month)}-${_two(recordedAt.day)}';
    // The title keeps one line at normal text sizes; at 2.0× a single line
    // would clip the only label the row has.
    final titleLines = MediaQuery.textScalerOf(context).scale(1) >= 2.0 ? 2 : 1;
    final dateColumn = dateText == null
        ? null
        : Text(
            dateText,
            key: ValueKey('recording-date-$path'),
            maxLines: 1,
            textAlign: TextAlign.end,
            overflow: TextOverflow.ellipsis,
            style: AppType.meta.copyWith(color: context.appColors.textMuted),
          );
    // Multi-select and the「当前详情」marker share one decoration; the marker
    // is suppressed in selection mode so it never reads as a checked row.
    final decorated = selected || (!selecting && current);
    // One row-level label keeps VoiceOver from stitching title, duration,
    // status, date and preview into five unrelated stops. The checkbox and the
    // trailing action stay outside the ExcludeSemantics subtree so they keep
    // their own states.
    final semanticsLabel = status != null && dateText != null
        ? l.libraryRowSemanticsStatusDate(
            recording.title,
            duration,
            status,
            dateText,
          )
        : status != null
        ? l.libraryRowSemanticsExtra(recording.title, duration, status)
        : dateText != null
        ? l.libraryRowSemanticsExtra(recording.title, duration, dateText)
        : l.libraryRowSemantics(recording.title, duration);
    void openContextMenuAtCenter() {
      final rect = _rowRect(context);
      unawaited(_showContextMenu(context, rect?.center ?? Offset.zero));
    }

    final VoidCallback? effectiveOnTap = selecting
        ? (recording.audioLocked ? null : onSelected)
        : onSelect == null
        ? () => RecordingNavigation.open(context, reference)
        : () => onSelect!(reference);

    KeyEventResult handleRowKey(FocusNode rowFocus, KeyEvent event) {
      if (!rowFocus.hasPrimaryFocus) return KeyEventResult.ignored;
      if (event is KeyUpEvent) return KeyEventResult.ignored;
      final isDown = event is KeyDownEvent;
      final keyboard = HardwareKeyboard.instance;
      final key = event.logicalKey;
      final isEnter =
          key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter;
      final isMenu =
          key == LogicalKeyboardKey.contextMenu ||
          (keyboard.isShiftPressed && key == LogicalKeyboardKey.f10);
      final isCommandDown =
          keyboard.isMetaPressed && key == LogicalKeyboardKey.arrowDown;
      if (selecting) {
        if (key == LogicalKeyboardKey.space || isEnter) {
          if (isDown) effectiveOnTap?.call();
          return KeyEventResult.handled;
        }
        if (isCommandDown) return KeyEventResult.handled;
        if (isMenu) {
          if (isDown) openContextMenuAtCenter();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (key == LogicalKeyboardKey.space) {
        if (isDown && !recording.audioLocked && !encryptedRaw) {
          unawaited(_play(context));
        }
        return KeyEventResult.handled;
      }
      if (isCommandDown) {
        if (isDown) effectiveOnTap?.call();
        return KeyEventResult.handled;
      }
      if (isEnter) {
        if (isDown) onRename?.call();
        return KeyEventResult.handled;
      }
      if (isMenu) {
        if (isDown) openContextMenuAtCenter();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    return Semantics(
      key: ValueKey('local-row-semantics-$path'),
      container: true,
      selected: selected,
      button: true,
      label: semanticsLabel,
      customSemanticsActions: {
        CustomSemanticsAction(label: l.libraryActionMenu):
            openContextMenuAtCenter,
      },
      child: Container(
        key: ValueKey('recording-row-selection-bar-$path'),
        child: Material(
          color: Colors.transparent,
          child: Stack(
            children: [
              if (decorated)
                Positioned.fill(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.xs,
                      vertical: AppSpacing.xxs,
                    ),
                    child: DecoratedBox(
                      key: ValueKey('recording-row-selection-fill-$path'),
                      decoration: BoxDecoration(
                        color: context.appColors.selected,
                        borderRadius: AppRadius.rowBorder,
                      ),
                    ),
                  ),
                ),
              _RowKeyGuard(
                onKeyEvent: handleRowKey,
                builder: (context, rowFocusNode) => InkWell(
                  key: ValueKey('recording-row-$path'),
                  focusNode: rowFocusNode,
                  borderRadius: AppRadius.rowBorder,
                  splashFactory: NoSplash.splashFactory,
                  hoverColor: context.appColors.hover,
                  onLongPress: onLongPress == null
                      ? null
                      : () {
                          rowFocusNode.requestFocus();
                          onLongPress!.call();
                        },
                  onSecondaryTapDown: (details) {
                    rowFocusNode.requestFocus();
                    _showContextMenu(context, details.globalPosition);
                  },
                  onTap: effectiveOnTap == null
                      ? null
                      : () {
                          rowFocusNode.requestFocus();
                          effectiveOnTap();
                        },
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: AppLayout.localRowHeight,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                        vertical: AppSpacing.xs,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          if (selecting)
                            // 24 pt footprint instead of the Material default 48 pt
                            // padded box: the checkbox must not push the title in.
                            SizedBox(
                              width: 24,
                              height: 24,
                              child: Center(
                                child: Checkbox(
                                  value: selected,
                                  materialTapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  visualDensity: VisualDensity.compact,
                                  onChanged:
                                      recording.audioLocked ||
                                          onSelected == null
                                      ? null
                                      : (_) => onSelected?.call(),
                                ),
                              ),
                            )
                          else
                            Padding(
                              padding: const EdgeInsets.only(
                                right: AppSpacing.md,
                              ),
                              child: _AudioTileIcon(
                                selected: decorated,
                                identity: path,
                              ),
                            ),
                          Expanded(
                            child: ExcludeSemantics(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _AudioTitle(
                                    name: recording.title,
                                    duration: duration,
                                    lines: titleLines,
                                  ),
                                  const SizedBox(height: AppSpacing.xxs),
                                  Row(
                                    children: [
                                      Expanded(
                                        // The row only listens to the narrow
                                        // transcription signal for its own label:
                                        // chunk progress never rebuilds the library.
                                        child:
                                            ValueListenableBuilder<
                                              LocalTranscriptionProgress?
                                            >(
                                              valueListenable:
                                                  c.localTranscription,
                                              builder: (context, _, _) {
                                                final running = c
                                                    .localTranscriptionFor(
                                                      path,
                                                    );
                                                final label = running == null
                                                    ? status
                                                    : running.cancelling
                                                    ? l.libraryCancellingTranscription
                                                    : running.starting
                                                    ? l.libraryPreparingTranscription
                                                    : l.libraryTranscribingPercent(
                                                        (running.fraction * 100)
                                                            .round()
                                                            .clamp(0, 100),
                                                      );
                                                if (label == null) {
                                                  return const SizedBox.shrink();
                                                }
                                                return Text(
                                                  label,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: AppType.meta.copyWith(
                                                    color: context
                                                        .appColors
                                                        .textSecondary,
                                                  ),
                                                );
                                              },
                                            ),
                                      ),
                                      if (dateColumn != null) ...[
                                        const SizedBox(width: AppSpacing.sm),
                                        // The date is a fixed-width trailing column at
                                        // normal sizes, so the status absorbs the
                                        // remaining width and only the date stays flush
                                        // with the row end. At larger scales its width
                                        // can exceed the row: share the space instead of
                                        // overflowing.
                                        if (MediaQuery.textScalerOf(context)
                                                .scale(1) >=
                                            1.3)
                                          Expanded(child: dateColumn)
                                        else
                                          dateColumn,
                                      ],
                                    ],
                                  ),
                                  if (text.isNotEmpty && !selecting) ...[
                                    const SizedBox(height: AppSpacing.xxs),
                                    Text(
                                      text,
                                      key: ValueKey('recording-preview-$path'),
                                      // 18 + 16 + 16, two 2 pt gaps and 8 pt padding.
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: AppType.meta.copyWith(
                                        color: context.appColors.textSecondary,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                          // The lock is outside every `selecting` branch: a row that
                          // cannot be checked must keep saying why while the checkbox
                          // is disabled.
                          if (recording.audioLocked)
                            Padding(
                              padding: const EdgeInsets.only(
                                top: AppSpacing.xxs,
                                left: AppSpacing.sm,
                              ),
                              child: Tooltip(
                                message: l.libraryLockedSelectAfterSave,
                                child: Icon(
                                  Icons.lock_outline_rounded,
                                  color: context.appColors.iconMuted,
                                  size: 12,
                                ),
                              ),
                            ),
                          if (selecting) const SizedBox(width: AppSpacing.sm),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static String _two(int value) => value.toString().padLeft(2, '0');
}

enum _LocalRowAction {
  select,
  play,
  rename,
  transcribe,
  cancelTranscribe,
  reveal,
  share,
  delete,
}

enum _DeviceRowAction {
  select,
  download,
  downloadAndTranscribe,
  cancelTranscribe,
  delete,
  rename,
}

/// Shared row context-menu item.
///
/// Disabled entries stay visible so the menu does not change height between
/// states; the optional [hint] is used for the device rename explanation.
PopupMenuItem<T> _rowMenuItem<T>({
  required BuildContext context,
  required Key key,
  required T value,
  required String label,
  required bool enabled,
  String? hint,
}) {
  final colors = context.appColors;
  final color = enabled ? colors.textPrimary : colors.textMuted;
  return PopupMenuItem<T>(
    key: key,
    value: value,
    enabled: enabled,
    // In material_ui 1.11 `height` is a minimum height, so the two-line hint
    // variant can still grow with large text instead of clipping.
    height: hint == null ? kMinInteractiveDimension : 60,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Tooltip(
          message: label,
          excludeFromSemantics: true,
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AppType.rowTitle.copyWith(color: color),
          ),
        ),
        if (hint != null) ...[
          const SizedBox(height: AppSpacing.xxs),
          Tooltip(
            message: hint,
            excludeFromSemantics: true,
            child: Text(
              hint,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.meta.copyWith(color: colors.textMuted),
            ),
          ),
        ],
      ],
    ),
  );
}

/// Single local-recording rename dialog (row context menu).
///
/// The batch dialog owns bulk templates; this one reuses the same label
/// validation and keeps the `fileId_` prefix via [ExportCatalog].
class _RenameLocalDialog extends StatefulWidget {
  const _RenameLocalDialog({required this.path});

  final String path;

  @override
  State<_RenameLocalDialog> createState() => _RenameLocalDialogState();
}

class _RenameLocalDialogState extends State<_RenameLocalDialog> {
  late final _input = TextEditingController(
    text: ExportCatalog.editableLabelFromPath(widget.path),
  );
  String? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _submit() {
    final error = ExportCatalog.validateLabel(_input.text, l10n: context.l10n);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, _input.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return AlertDialog(
      scrollable: true,
      title: Text(l.libraryRenameRecordingTitle),
      content: TextField(
        key: ValueKey('local-row-rename-input-${widget.path}'),
        controller: _input,
        autofocus: true,
        maxLength: 100,
        decoration: InputDecoration(
          labelText: l.libraryRecordingNameLabel,
          errorText: _error,
          counterText: '',
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l.commonCancel),
        ),
        FilledButton(onPressed: _submit, child: Text(l.librarySave)),
      ],
    );
  }
}

/// Device-side file row: export / delete only (no playback).
/// Playback is available after Wi‑Fi export under「已导出（本地）」.
class _DeviceFileTile extends StatefulWidget {
  const _DeviceFileTile({
    required this.file,
    required this.selecting,
    required this.selected,
    required this.hasLocal,
    required this.downloading,
    this.localPath,
    this.current = false,
    this.locked = false,
    this.deleting = false,
    this.onTap,
    this.onLongPress,
    this.onSelectRow,
    this.onToggleSelected,
    this.onExport,
    this.showDownloadAndTranscribe = false,
    this.onDownloadAndTranscribe,
    this.onCancelTranscribe,
    this.onCancelDownload,
    this.onDelete,
  });

  final OfflineFileEntry file;
  final String? localPath;
  final bool selecting;
  final bool selected;

  /// This row owns the detail pane (workbench). Shown only outside selection
  /// mode; it never changes the checkbox value.
  final bool current;

  /// The row's recording is still being saved; the checkbox and every
  /// mutation are disabled, and a 12 pt lock explains why.
  final bool locked;

  final bool hasLocal;
  final bool downloading;
  final bool deleting;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  /// Context-menu「选择」: enter selection mode with this device row checked.
  final VoidCallback? onSelectRow;

  /// Selection toggle for the real checkbox. Null while the row is locked or
  /// the tab is busy, matching the row's tap availability.
  final VoidCallback? onToggleSelected;
  final VoidCallback? onExport;

  /// Only shown when ASR is configured so existing menu contracts stay intact.
  final bool showDownloadAndTranscribe;
  final VoidCallback? onDownloadAndTranscribe;

  /// Cancels an active offline transcription for this device recording's local copy.
  final VoidCallback? onCancelTranscribe;

  /// Shown while this row's manual/batch pull can be interrupted. Null for a
  /// background auto transfer, which has no user-facing cancel.
  final VoidCallback? onCancelDownload;
  final VoidCallback? onDelete;

  @override
  State<_DeviceFileTile> createState() => _DeviceFileTileState();
}

class _DeviceFileTileState extends State<_DeviceFileTile> {
  LocalTranscriptionProgress? _runningTranscription(RecorderController c) {
    final localPath = widget.localPath ?? c.localPathFor(widget.file.fileId);
    if (localPath != null) {
      final byPath = c.localTranscriptionFor(localPath);
      if (byPath != null) return byPath;
    }
    final job = c.localTranscription.value;
    if (job != null && job.fileId == widget.file.fileId) return job;
    return null;
  }

  /// Secondary-click menu scoped to this row. It never touches selection.
  Future<void> _showContextMenu(
    BuildContext context,
    Offset globalPosition,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final c = context.read<RecorderController>();
    final job = _runningTranscription(c);
    final l = context.l10n;
    final renameHint = l.libraryDeviceRenameUnsupported;
    final action = await showMenu<_DeviceRowAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(globalPosition, globalPosition),
        Offset.zero & overlay.size,
      ),
      items: [
        _rowMenuItem(
          context: context,
          key: ValueKey('device-row-menu-${widget.file.fileId}-select'),
          value: _DeviceRowAction.select,
          label: l.librarySelect,
          enabled: widget.onSelectRow != null,
        ),
        _rowMenuItem(
          context: context,
          key: ValueKey('device-row-menu-${widget.file.fileId}'),
          value: _DeviceRowAction.download,
          label: l.libraryDownload,
          enabled: widget.onExport != null,
        ),
        if (job != null)
          _rowMenuItem(
            context: context,
            key: ValueKey(
              'device-row-menu-${widget.file.fileId}-cancel-transcribe',
            ),
            value: _DeviceRowAction.cancelTranscribe,
            label: l.libraryCancelTranscribe,
            enabled: !job.cancelling && widget.onCancelTranscribe != null,
          )
        else if (widget.showDownloadAndTranscribe)
          _rowMenuItem(
            context: context,
            key: ValueKey('device-row-menu-${widget.file.fileId}-transcribe'),
            value: _DeviceRowAction.downloadAndTranscribe,
            label: widget.hasLocal
                ? l.libraryTranscribe
                : l.libraryDownloadAndTranscribe,
            enabled: !widget.locked && widget.onDownloadAndTranscribe != null,
          ),
        _rowMenuItem(
          context: context,
          key: ValueKey('device-row-menu-${widget.file.fileId}-delete'),
          value: _DeviceRowAction.delete,
          label: l.libraryDeleteMenu,
          enabled: widget.onDelete != null,
        ),
        _rowMenuItem(
          context: context,
          key: ValueKey('device-row-menu-${widget.file.fileId}-rename'),
          value: _DeviceRowAction.rename,
          label: l.libraryRename,
          enabled: false,
          hint: renameHint,
        ),
      ],
    );
    if (action == null || !context.mounted) return;
    switch (action) {
      case _DeviceRowAction.select:
        widget.onSelectRow?.call();
      case _DeviceRowAction.download:
        widget.onExport?.call();
      case _DeviceRowAction.downloadAndTranscribe:
        widget.onDownloadAndTranscribe?.call();
      case _DeviceRowAction.cancelTranscribe:
        widget.onCancelTranscribe?.call();
      case _DeviceRowAction.delete:
        widget.onDelete?.call();
      case _DeviceRowAction.rename:
        // The device protocol has no rename frame; the item is always
        // disabled and kept visible only to explain why.
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.read<RecorderController>();
    final l = context.l10n;
    final file = widget.file;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    // The actions are always painted: a hover-only reveal left a transparent
    // 48 pt hit target that Tab, VoiceOver and pointer could reach but nobody
    // could see. They were already laid out at every opacity, so showing them
    // costs no row height and never reflows.
    // Multi-select and the「当前详情」marker share one decoration; the marker
    // is suppressed in selection mode so it never reads as a checked row.
    final decorated = widget.selected || (!widget.selecting && widget.current);
    final semanticsLabel = widget.hasLocal
        ? l.libraryDeviceRowSemanticsDownloaded(file.title, file.sizeLabel)
        : l.libraryRowSemantics(file.title, file.sizeLabel);
    void openContextMenuAtCenter() {
      final box = context.findRenderObject() as RenderBox?;
      final center = box == null
          ? Offset.zero
          : box.localToGlobal(box.size.center(Offset.zero));
      unawaited(_showContextMenu(context, center));
    }

    KeyEventResult handleRowKey(FocusNode rowFocus, KeyEvent event) {
      if (!rowFocus.hasPrimaryFocus) return KeyEventResult.ignored;
      if (event is KeyUpEvent) return KeyEventResult.ignored;
      final isDown = event is KeyDownEvent;
      final keyboard = HardwareKeyboard.instance;
      final key = event.logicalKey;
      final isEnter =
          key == LogicalKeyboardKey.enter ||
          key == LogicalKeyboardKey.numpadEnter;
      final isMenu =
          key == LogicalKeyboardKey.contextMenu ||
          (keyboard.isShiftPressed && key == LogicalKeyboardKey.f10);
      final isCommandDown =
          keyboard.isMetaPressed && key == LogicalKeyboardKey.arrowDown;
      if (widget.selecting) {
        if (key == LogicalKeyboardKey.space || isEnter) {
          if (isDown) widget.onTap?.call();
          return KeyEventResult.handled;
        }
        if (isCommandDown) return KeyEventResult.handled;
        if (isMenu) {
          if (isDown) openContextMenuAtCenter();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }
      if (key == LogicalKeyboardKey.space || isEnter) {
        return KeyEventResult.ignored;
      }
      if (isCommandDown) {
        if (isDown) widget.onTap?.call();
        return KeyEventResult.handled;
      }
      if (isMenu) {
        if (isDown) openContextMenuAtCenter();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    return Semantics(
      key: ValueKey('device-row-semantics-${file.fileId}'),
      container: true,
      selected: widget.selected,
      button: true,
      label: semanticsLabel,
      customSemanticsActions: {
        CustomSemanticsAction(label: l.libraryActionMenu):
            openContextMenuAtCenter,
      },
      child: Container(
        key: ValueKey('device-recording-row-selection-bar-${file.fileId}'),
        child: Material(
          color: Colors.transparent,
          child: Stack(
            children: [
              if (decorated)
                Positioned.fill(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.xs,
                      vertical: AppSpacing.xxs,
                    ),
                    child: DecoratedBox(
                      key: ValueKey(
                        'device-recording-row-selection-fill-${file.fileId}',
                      ),
                      decoration: BoxDecoration(
                        color: context.appColors.selected,
                        borderRadius: AppRadius.rowBorder,
                      ),
                    ),
                  ),
                ),
              _RowKeyGuard(
                onKeyEvent: handleRowKey,
                builder: (context, rowFocusNode) => InkWell(
                  key: ValueKey('device-recording-row-${file.fileId}'),
                  focusNode: rowFocusNode,
                  borderRadius: AppRadius.rowBorder,
                  splashFactory: NoSplash.splashFactory,
                  hoverColor: context.appColors.hover,
                  onLongPress: widget.onLongPress == null
                      ? null
                      : () {
                          rowFocusNode.requestFocus();
                          widget.onLongPress!.call();
                        },
                  onSecondaryTapDown: (details) {
                    rowFocusNode.requestFocus();
                    _showContextMenu(context, details.globalPosition);
                  },
                  onTap: widget.onTap == null
                      ? null
                      : () {
                          rowFocusNode.requestFocus();
                          widget.onTap!.call();
                        },
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: AppLayout.deviceRowHeight,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: AppSpacing.md,
                        vertical: AppSpacing.sm,
                      ),
                      child: Row(
                        children: [
                          if (widget.selecting) ...[
                            // 24 pt footprint instead of the Material default
                            // 48 pt padded box, which grew the 56 pt row.
                            SizedBox(
                              width: 24,
                              height: 24,
                              child: Center(
                                child: Checkbox(
                                  key: ValueKey(
                                    'device-select-checkbox-${file.fileId}',
                                  ),
                                  value: widget.selected,
                                  materialTapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  visualDensity: VisualDensity.compact,
                                  onChanged: widget.onToggleSelected == null
                                      ? null
                                      : (_) => widget.onToggleSelected!(),
                                ),
                              ),
                            ),
                            const SizedBox(width: AppSpacing.sm),
                          ],
                          _AudioTileIcon(
                            selected: decorated,
                            identity: file.fileId.toString(),
                          ),
                          const SizedBox(width: AppSpacing.md),
                          Expanded(
                            // The row Semantics node carries title/status;
                            // excluding the duplicate text nodes keeps screen
                            // readers from reading the row twice. The checkbox
                            // stays outside so its checked state is still
                            // announced separately.
                            child: ExcludeSemantics(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  _AudioTitle(
                                    name: file.title,
                                    duration: FilesBody.formatDuration(
                                      Duration(milliseconds: file.durationMs),
                                    ),
                                    lines:
                                        MediaQuery.textScalerOf(context)
                                                .scale(1) >=
                                            1.3
                                        ? 2
                                        : 1,
                                  ),
                                  const SizedBox(height: AppSpacing.xxs),
                                  ValueListenableBuilder<
                                    LocalTranscriptionProgress?
                                  >(
                                    valueListenable: c.localTranscription,
                                    builder: (context, _, _) {
                                      final running = _runningTranscription(c);
                                      final label = running == null
                                          ? (widget.hasLocal
                                                ? l.libraryDeviceMetaDownloaded(
                                                    file.sizeLabel,
                                                  )
                                                : file.sizeLabel)
                                          : running.cancelling
                                          ? l.libraryCancellingTranscription
                                          : running.starting
                                          ? l.libraryPreparingTranscription
                                          : l.libraryTranscribingPercent(
                                              (running.fraction * 100)
                                                  .round()
                                                  .clamp(0, 100),
                                            );
                                      return Text(
                                        label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: AppType.meta.copyWith(
                                          color:
                                              context.appColors.textSecondary,
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ),
                            ),
                          ),
                          // The lock is outside every `selecting` branch: a row
                          // that cannot be checked must keep saying why while the
                          // checkbox is disabled.
                          if (widget.locked)
                            Padding(
                              padding: const EdgeInsets.only(
                                left: AppSpacing.sm,
                              ),
                              child: Tooltip(
                                message: l.libraryLockedSelectAfterSave,
                                child: Icon(
                                  Icons.lock_outline_rounded,
                                  color: context.appColors.iconMuted,
                                  size: 12,
                                ),
                              ),
                            ),
                          if (!widget.selecting)
                            ValueListenableBuilder<LocalTranscriptionProgress?>(
                              valueListenable: c.localTranscription,
                              builder: (context, _, _) {
                                final running = _runningTranscription(c);
                                return Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (widget.downloading &&
                                        widget.onCancelDownload != null)
                                      IconButton(
                                        key: ValueKey(
                                          'device-cancel-download-${file.fileId}',
                                        ),
                                        tooltip: l.libraryCancelDownload,
                                        onPressed: widget.onCancelDownload,
                                        icon: Icon(
                                          Icons.close_rounded,
                                          color: context.appColors.danger,
                                        ),
                                      )
                                    else if (running != null &&
                                        widget.onCancelTranscribe != null)
                                      IconButton(
                                        key: ValueKey(
                                          'device-cancel-transcribe-${file.fileId}',
                                        ),
                                        tooltip: l.libraryCancelTranscribe,
                                        onPressed: running.cancelling
                                            ? null
                                            : widget.onCancelTranscribe,
                                        icon: Icon(
                                          Icons.close_rounded,
                                          color: running.cancelling
                                              ? context.appColors.iconMuted
                                              : context.appColors.danger,
                                        ),
                                      )
                                    else
                                      // The row label already announces「已下载」, so
                                      // the disabled download button must not add a
                                      // second, node-only stop. Excluding the whole
                                      // button (not just the icon) also drops the
                                      // IconButton's own button/enabled semantics.
                                      ExcludeSemantics(
                                        excluding:
                                            widget.hasLocal &&
                                            !widget.downloading,
                                        child: IconButton(
                                          tooltip: widget.hasLocal
                                              ? l.libraryDownloaded
                                              : widget.downloading
                                              ? l.libraryDownloading
                                              : l.libraryDownloadOverBluetooth,
                                          onPressed: widget.onExport,
                                          icon: widget.downloading
                                              ? _deviceRowSpinner(
                                                  reduceMotion: reduceMotion,
                                                  color:
                                                      context.appColors.success,
                                                  strokeWidth: 2.5,
                                                  staticIcon:
                                                      Icons.downloading_rounded,
                                                )
                                              : Icon(
                                                  widget.hasLocal
                                                      ? Icons
                                                            .download_done_rounded
                                                      : Icons.download_rounded,
                                                  color:
                                                      widget.hasLocal ||
                                                          widget.onExport ==
                                                              null
                                                      ? context
                                                            .appColors
                                                            .iconMuted
                                                      : context
                                                            .appColors
                                                            .success,
                                                ),
                                        ),
                                      ),
                                    IconButton(
                                      tooltip: widget.deleting
                                          ? l.libraryDeletingDevice
                                          : l.libraryDeleteOnDevice,
                                      onPressed: widget.onDelete,
                                      icon: widget.deleting
                                          ? _deviceRowSpinner(
                                              reduceMotion: reduceMotion,
                                              color: context.appColors.danger,
                                              strokeWidth: 2,
                                              staticIcon:
                                                  Icons.hourglass_top_rounded,
                                            )
                                          : Icon(
                                              Icons.delete_outline_rounded,
                                              // A visible but disabled destructive
                                              // control must not keep the danger
                                              // colour; muted marks it unclickable.
                                              color: widget.onDelete == null
                                                  ? context.appColors.iconMuted
                                                  : context.appColors.danger,
                                            ),
                                    ),
                                  ],
                                );
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
