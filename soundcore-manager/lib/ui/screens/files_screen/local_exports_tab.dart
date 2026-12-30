part of '../files_screen.dart';

class _LocalExportsTab extends StatefulWidget {
  const _LocalExportsTab({
    super.key,
    required this.paths,
    required this.query,
    required this.sort,
    required this.searchController,
    required this.onQueryChanged,
    required this.onSortChanged,
    required this.onShowDeviceTab,
    this.searchFocusNode,
    this.onSelect,
    this.revealInFinder,
    this.highlightPath,
    this.highlightFileId,
  });

  final List<String> paths;
  final String query;
  final RecordingSort sort;
  final TextEditingController searchController;
  final FocusNode? searchFocusNode;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<RecordingSort> onSortChanged;

  /// Current-detail row (wide/medium workbench). Null keeps no marker.
  final String? highlightPath;
  final int? highlightFileId;

  /// Empty-state secondary action: reveal the device inventory tab.
  final VoidCallback onShowDeviceTab;

  /// Optional test seam for「在 Finder 中显示」; null keeps `open -R`.
  final Future<void> Function(String path)? revealInFinder;

  /// Non-null in the wide/medium workbench; row taps then update the detail
  /// pane instead of pushing a route.
  final ValueChanged<RecordingReference>? onSelect;

  @override
  State<_LocalExportsTab> createState() => _LocalExportsTabState();
}

class _LocalExportsTabState extends State<_LocalExportsTab>
    with AutomaticKeepAliveClientMixin {
  final Set<String> _selected = {};
  bool _selecting = false;
  bool _saving = false;
  bool _deleting = false;
  bool _renaming = false;
  final FocusNode _listFocusNode = FocusNode(
    debugLabel: 'local-recordings-list',
  );

  @override
  void dispose() {
    _listFocusNode.dispose();
    super.dispose();
  }

  /// Drops keyboard focus from this tab's list and rows when the tab hides.
  void unfocusList() {
    if (_listFocusNode.hasFocus) _listFocusNode.unfocus();
  }

  /// True between the start and the end of [refreshLocalFiles] so the stale
  /// strip can say「正在重新读取本地库…」without the controller's failure flag
  /// flickering off at the entry of a retry.
  bool _retryingLocal = false;
  BatchTaskView? _taskView;
  Set<String> _deleteRetryPaths = const <String>{};
  int _taskEpoch = 0;

  // §8.1: each tab keeps its own selection. The local selection lives in this
  // State, so the tab must stay alive while the device tab is shown.
  @override
  bool get wantKeepAlive => true;

  @override
  void didUpdateWidget(covariant _LocalExportsTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The parent rebuilds `paths` from the controller catalog. Prune vanished
    // rows here (never in build); audio-locked rows are filtered as a derived
    // set so they stay selected if the lock clears later.
    if (_selected.isNotEmpty && !identical(oldWidget.paths, widget.paths)) {
      final available = widget.paths.toSet();
      _selected.removeWhere((path) => !available.contains(path));
    }
  }

  /// Called after WAV cleanup replaced selected WAV paths with their Opus.
  void retainPaths(Set<String> available) {
    if (!mounted || _selected.isEmpty) return;
    final next = _selected.where(available.contains).toSet();
    if (next.length == _selected.length) return;
    setState(() {
      _selected
        ..clear()
        ..addAll(next);
      if (_selected.isEmpty) _selecting = false;
    });
  }

  void _clearSearch() {
    widget.searchController.clear();
    widget.onQueryChanged('');
  }

  /// Paths in the exact order the local list shows them.
  ///
  /// The default view (empty query, newest first) is already the order
  /// `RecorderController.exportedPaths` maintains, so a large library can skip
  /// the regex-heavy filter/sort pass. Unsorted input still takes the normal
  /// path, which keeps hand-seeded fixtures and every other sort exact.
  List<String> _visiblePaths(RecorderController c) {
    if (widget.query.trim().isEmpty &&
        widget.sort == RecordingSort.newest &&
        FileLibrary.isNewestOrdered(widget.paths)) {
      return widget.paths;
    }
    return FileLibrary.localPaths(
      paths: widget.paths,
      query: widget.query,
      transcriptsByPath: c.transcriptsByPath,
      sort: widget.sort,
      durationForPath: c.localDurationForPath,
      // Search what the row actually shows: unnamed recordings display a date
      // title, and the preview uses alias-resolved / fileId-fallback text.
      displayTextForPath: (path) {
        final view = c.recordingView(
          RecordingReference(fileId: c.fileIdFromPath(path), path: path),
        );
        return '${view.title}\n${c.transcriptForPath(path) ?? ''}';
      },
    );
  }

  /// Batch rename shares the controller's local-mutation guard. The dialog is
  /// never opened while an export/download owns the local files.
  bool _renameBusy(RecorderController c) =>
      c.phase == AppPhase.busy ||
      c.isExporting ||
      c.isWifiExportSession ||
      c.autoTransferActive ||
      c.activeBleDownloadFileId != null;

  /// One local write at a time.
  ///
  /// Single-row rename keeps this true through the controller's disk write and
  /// metadata persistence, not just while its dialog is open, so no share or
  /// delete can interleave with the rename.
  bool get _mutationInFlight => _saving || _deleting || _renaming;

  void _toggleSelecting() {
    setState(() {
      _selecting = !_selecting;
      if (!_selecting) _selected.clear();
    });
  }

  bool _isSelectablePath(RecorderController controller, String path) =>
      !controller
          .recordingView(
            RecordingReference(
              fileId: controller.fileIdFromPath(path),
              path: path,
            ),
          )
          .audioLocked;

  /// True when this row is the reference the detail pane is showing.
  ///
  /// Path wins over id: the workbench hands over the exact row path, while a
  /// live/session reference may only carry a file id.
  bool _isHighlighted(RecorderController controller, String path) {
    final highlightPath = widget.highlightPath;
    if (highlightPath != null) return highlightPath == path;
    final highlightFileId = widget.highlightFileId;
    return highlightFileId != null &&
        highlightFileId == controller.fileIdFromPath(path);
  }

  /// The raw selection limited to rows that still exist and are not
  /// audio-locked; the toolbar count and every batch action use this view.
  ///
  /// [availablePaths] lets build reuse its `paths` set instead of allocating a
  /// second copy for the same frame.
  Set<String> _effectiveSelected(
    RecorderController controller, {
    Set<String>? availablePaths,
  }) {
    if (_selected.isEmpty) return const {};
    final available = availablePaths ?? widget.paths.toSet();
    return {
      for (final path in _selected)
        if (available.contains(path) && _isSelectablePath(controller, path))
          path,
    };
  }

  /// Live count for the non-current-tab indicator (keepAlive keeps this State
  /// alive while the device tab is shown).
  int get selectedCount {
    if (!mounted || !_selecting) return 0;
    return _effectiveSelected(context.read<RecorderController>()).length;
  }

  Future<void> _saveSelected(BuildContext context, Set<String> selected) async {
    final controller = context.read<RecorderController>();
    if (selected.isEmpty ||
        _mutationInFlight ||
        controller.batchTranscriptionActive) {
      return;
    }
    final l = context.l10n;
    setState(() => _saving = true);
    try {
      final paths = await controller.prepareLocalSharePaths(selected);
      if (!context.mounted) return;
      if (paths.isEmpty) throw StateError('selected_file_missing');

      final box = context.findRenderObject() as RenderBox?;
      final origin = box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size;
      final result = await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: l.libraryShareTitle,
          subject: l.libraryShareSubject,
          sharePositionOrigin: origin,
        ),
      );
      if (!mounted) return;
      if (result.status == ShareResultStatus.success) {
        setState(() {
          _selecting = false;
          _selected.clear();
        });
      }
    } on LocalSharePreparationException catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l.libraryShareFailedCount(error.failed.length))),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.libraryShareMenuFailed)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Shared local-delete confirmation copy for batch and context-menu deletes.
  ///
  /// Both entries explain the same consequences (transcript/speaker/translation
  /// sidecars plus the same recording's `.wav`/`.opus`/`.ogg`/`.opus.bin`
  /// copies). Only the wording differs: a context-menu delete names one file
  /// instead of claiming 「所选的 N 个」 while nothing is selected. The lock
  /// guard is shared; the destructive contract does not depend on how the
  /// delete was started.
  Future<bool> _confirmLocalDelete(
    BuildContext context, {
    required int count,
    required int hiddenCount,
    bool single = false,
  }) async {
    final l = context.l10n;
    final title = single
        ? l.libraryDeleteLocalSingleTitle
        : l.libraryDeleteLocalBatchTitle;
    final body = single
        ? l.libraryDeleteLocalSingleBody
        : hiddenCount > 0
        ? l.libraryDeleteLocalBatchBodyHidden(count, hiddenCount)
        : l.libraryDeleteLocalBatchBody(count);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l.commonCancel),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(
              l.libraryDelete,
              style: AppType.button.copyWith(color: context.appColors.coralText),
            ),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  /// Outcome of the tab-owned state, with an active controller task of an owned
  /// kind overlaid ahead of it.
  BatchTaskView? _taskFor(RecorderController c) {
    final view = resolveBatchTaskView(
      owned: _taskView,
      controllerTask: c.batchTask,
      kinds: const <BatchTaskKind>{
        BatchTaskKind.localDelete,
        BatchTaskKind.localTranscribe,
      },
      runEpoch: _taskEpoch,
    );
    if (view == null) return null;
    if (view.kind == BatchTaskKind.localDelete && view.isTerminal) {
      return view.copyWith(
        canRetry: _deleteRetryPaths.any(widget.paths.contains),
      );
    }
    return view.copyWith(canRetry: false);
  }

  /// Drops the tab-owned strip state and its retry snapshot.
  void _clearTask() {
    if (!mounted) return;
    setState(() {
      _taskView = null;
      _deleteRetryPaths = const <String>{};
    });
  }

  Widget _buildStrip(RecorderController controller, BatchTaskView task) {
    final isDelete = task.kind == BatchTaskKind.localDelete;
    return BatchTaskStrip(
      key: ValueKey(
        isDelete ? 'local-delete-task-strip' : 'local-transcribe-progress',
      ),
      view: task,
      onStop: task.kind == BatchTaskKind.localTranscribe
          ? controller.cancelBatchTranscription
          : null,
      onRetry: task.canRetry && task.isTerminal && isDelete
          ? () => _runDeleteSelected(context, retryPaths: _deleteRetryPaths)
          : null,
      onDismiss: _clearTask,
      onAutoDismiss: task.isTerminal ? _clearTask : null,
    );
  }

  Future<void> _deleteSelected(
    BuildContext context, {
    required Set<String> selected,
    required int hiddenCount,
  }) async {
    if (selected.isEmpty ||
        _mutationInFlight ||
        context.read<RecorderController>().batchTranscriptionActive) {
      return;
    }
    final confirmed = await _confirmLocalDelete(
      context,
      count: selected.length,
      hiddenCount: hiddenCount,
    );
    if (!confirmed || !context.mounted) return;
    await _runDeleteSelected(context, selection: selected);
  }

  /// Single-row delete from the row context menu.
  ///
  /// Uses the same confirmation contract and
  /// [RecorderController.deleteLocalExports] guard as the batch path, with the
  /// one-file wording. A context-menu delete never changes the current
  /// selection, so a failure only reports and leaves the row in place.
  Future<void> _deleteOne(BuildContext context, String path) async {
    final controller = context.read<RecorderController>();
    if (_mutationInFlight || controller.batchTranscriptionActive) return;
    final confirmed = await _confirmLocalDelete(
      context,
      count: 1,
      hiddenCount: 0,
      single: true,
    );
    if (!confirmed || !context.mounted) return;
    setState(() => _deleting = true);
    ({int deleted, List<String> failed}) result;
    try {
      result = await controller.deleteLocalExports([path]);
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
    if (!context.mounted) return;

    final failed =
        result.failed.isNotEmpty || controller.exportedPaths.contains(path);
    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failed ? l.libraryDeleteFailed : l.libraryDeletedCount(1),
        ),
      ),
    );
  }

  /// Single-row share from the row context menu.
  ///
  /// The share sheet is anchored to the row rect in screen coordinates, and
  /// the selection is left untouched (unlike the batch save button).
  Future<void> _shareOne(
    BuildContext context,
    String path,
    Rect? origin,
  ) async {
    if (_mutationInFlight) return;
    final l = context.l10n;
    setState(() => _saving = true);
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths([path]);
      if (paths.isEmpty) throw StateError('recording_file_missing');
      if (!context.mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: l.libraryShareTitle,
          subject: l.libraryShareSubject,
          sharePositionOrigin: origin,
        ),
      );
    } on LocalSharePreparationException catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(l.libraryShareFailedCount(error.failed.length))),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(l.libraryShareMenuFailed)));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Single-row rename from the row context menu.
  Future<void> _renameOne(BuildContext context, String path) async {
    if (_mutationInFlight) return;
    final controller = context.read<RecorderController>();
    if (_renameBusy(controller) || controller.batchTranscriptionActive) return;
    final view = controller.recordingView(
      RecordingReference(fileId: controller.fileIdFromPath(path), path: path),
    );
    if (view.audioLocked) return;

    setState(() => _renaming = true);
    try {
      final label = await showDialog<String>(
        context: context,
        builder: (_) => _RenameLocalDialog(path: path),
      );
      if (!mounted || label == null || !context.mounted) return;
      // Keep `_renaming` true through the controller's disk write and
      // transcript persistence: the dialog being gone does not mean the
      // rename finished. The shared lock closes rename/share/delete entries
      // until this await completes.
      await controller.renameLocalExport(path, label);
    } catch (error) {
      if (!context.mounted) return;
      // The controller already emits user-readable reasons for a rename
      // failure (`同名文件已存在`, `文件不存在`, `录音保存后再试`, ...). Show that
      // reason instead of collapsing every failure into the generic copy; only
      // an unknown or empty-message error gets the fallback.
      final reason = error is StateError ? error.message.trim() : '';
      final l = context.l10n;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(reason.isEmpty ? l.libraryRenameFailedGeneric : reason),
        ),
      );
    } finally {
      if (mounted) setState(() => _renaming = false);
    }
  }

  /// Single-row transcription from the row context menu.
  ///
  /// An existing transcript asks first (same dialog as the detail page); the
  /// controller then reports every failure as an outcome message, so there is
  /// no try/catch here.
  Future<void> _transcribeOne(BuildContext context, String path) async {
    if (_mutationInFlight) return;
    final controller = context.read<RecorderController>();
    if (controller.batchTranscriptionActive) return;
    final view = controller.recordingView(
      RecordingReference(fileId: controller.fileIdFromPath(path), path: path),
    );
    if (view.audioLocked) return;
    if (view.text.trim().isNotEmpty) {
      final confirmed = await confirmLocalTranscribe(context);
      if (!context.mounted || !confirmed) return;
    }
    final outcome = await controller.transcribeLocalExport(path);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(outcome.message)));
  }

  /// Row context-menu「选择」: enter selection mode and check exactly this row.
  ///
  /// Mirrors the device tab's `selectOnly`: an existing selection is replaced,
  /// so 「选择」 means the same thing on both tabs. Selection is
  /// non-destructive, so an export/auto-transfer window or an in-flight rename
  /// does not close it. A locked row has no checkbox target and is ignored
  /// here too.
  void _selectRow(String path) {
    final controller = context.read<RecorderController>();
    if (_deleting || controller.batchTranscriptionActive) return;
    final locked = controller
        .recordingView(
          RecordingReference(
            fileId: controller.fileIdFromPath(path),
            path: path,
          ),
        )
        .audioLocked;
    if (locked) return;
    setState(() {
      _selecting = true;
      _selected
        ..clear()
        ..add(path);
    });
  }

  /// Executes the already-confirmed batch delete and keeps its result in the
  /// pinned strip.
  ///
  /// A partial failure keeps exactly the still-present paths selected while
  /// selection mode is still active, so the toolbar can repeat just those.
  ///
  /// [retryPaths] is the failure snapshot kept from the previous run. It is
  /// intersected with the local paths that still exist and nothing else: rows
  /// the user checked after the outcome appeared are never deleted by the
  /// strip's Retry, which also works after selection mode was left. The
  /// snapshot is authoritative, so unchecking a failed row does not take it
  /// out of a Retry; to keep such a row, dismiss the strip instead. When
  /// omitted, [selection] (or the current selection) is used.
  Future<void> _runDeleteSelected(
    BuildContext context, {
    Set<String>? selection,
    Set<String>? retryPaths,
  }) async {
    if (_mutationInFlight) return;
    final List<String> requested;
    if (retryPaths != null) {
      final available = widget.paths.toSet();
      requested = retryPaths.where(available.contains).toList(growable: false);
      if (requested.isEmpty) {
        if (mounted) {
          setState(() {
            _taskView = null;
            _deleteRetryPaths = const <String>{};
          });
        }
        return;
      }
    } else {
      requested = (selection ?? _selected).toList(growable: false);
      if (requested.isEmpty) return;
    }
    final controller = context.read<RecorderController>();
    // Selections added after the confirmed call are not part of it; keep them
    // selected once the failures are folded back in.
    final requestedSet = requested.toSet();
    final untouched = _selected.where((p) => !requestedSet.contains(p)).toSet();
    final epoch = ++_taskEpoch;
    setState(() {
      _deleting = true;
      _taskView = BatchTaskView.preparing(
        BatchTaskKind.localDelete,
        runEpoch: epoch,
      );
      _deleteRetryPaths = const <String>{};
    });
    ({int deleted, List<String> failed}) result;
    try {
      result = await controller.deleteLocalExports(requested);
    } catch (error) {
      logAppError('local batch delete', error);
      if (mounted && context.mounted && epoch == _taskEpoch) {
        setState(() {
          _taskView = null;
          _deleteRetryPaths = const <String>{};
        });
      }
      return;
    } finally {
      // A throwing controller must not leave the local list locked forever.
      if (mounted) setState(() => _deleting = false);
    }
    if (!mounted || !context.mounted || epoch != _taskEpoch) return;

    // Failures are identified from the catalog, not the display strings: a
    // path that is still exported after the call was not deleted.
    final stillExported = controller.exportedPaths.toSet();
    final failedPaths = requested.where(stillExported.contains).toSet();
    final remaining = <String>{...untouched, ...failedPaths};
    final outcomeClass = classifyBatchOutcome(
      deleted: result.deleted,
      unconfirmed: failedPaths.length,
    );
    setState(() {
      if (_selecting) {
        _selected
          ..clear()
          ..addAll(remaining);
        _selecting = remaining.isNotEmpty;
      } else {
        _selected.clear();
      }
      switch (outcomeClass) {
        case BatchOutcomeClass.nothingToDo:
          _taskView = null;
          _deleteRetryPaths = const <String>{};
        case BatchOutcomeClass.succeeded:
          _taskView = BatchTaskView(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.succeeded,
            runEpoch: epoch,
            deleted: result.deleted,
          );
          _deleteRetryPaths = const <String>{};
        case BatchOutcomeClass.partial:
          _taskView = BatchTaskView(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.partial,
            runEpoch: epoch,
            deleted: result.deleted,
            failed: failedPaths.length,
            canRetry: true,
          );
          _deleteRetryPaths = failedPaths;
        case BatchOutcomeClass.failed:
          _taskView = BatchTaskView(
            kind: BatchTaskKind.localDelete,
            phase: BatchTaskPhase.failed,
            runEpoch: epoch,
            deleted: result.deleted,
            failed: failedPaths.length,
            canRetry: true,
          );
          _deleteRetryPaths = failedPaths;
      }
    });
  }

  /// Opens the batch rename dialog for the current local selection.
  ///
  /// Only the local tab calls this. Locked/exporting rows never open the
  /// dialog; the controller still runs its own guard for every item.
  Future<void> _renameSelected(BuildContext context) async {
    if (_mutationInFlight) return;
    final controller = context.read<RecorderController>();
    if (_renameBusy(controller) || controller.batchTranscriptionActive) return;

    final selected = <String>[
      for (final path in _visiblePaths(controller))
        if (_selected.contains(path)) path,
    ];
    // Hidden selections are still part of the batch; they follow the visible
    // list so {序号} matches what the user sees.
    for (final path in widget.paths) {
      if (_selected.contains(path) && !selected.contains(path)) {
        selected.add(path);
      }
    }
    if (selected.isEmpty) return;
    for (final path in selected) {
      final view = controller.recordingView(
        RecordingReference(fileId: controller.fileIdFromPath(path), path: path),
      );
      if (view.audioLocked) return;
    }

    setState(() => _renaming = true);
    final outcome = await showDialog<BatchRenameOutcome>(
      context: context,
      barrierDismissible: false,
      builder: (_) => BatchRenameDialog(paths: selected),
    );
    if (!mounted) return;

    setState(() {
      _renaming = false;
      if (outcome == null) return;
      if (outcome.failed.isEmpty) {
        _selected.clear();
        _selecting = false;
        return;
      }
      // Successes moved to paths that must not stay selected; failures kept
      // their original path and stay checked for a retry.
      _selected
        ..clear()
        ..addAll(outcome.failed.map((failure) => failure.path));
      _selecting = _selected.isNotEmpty;
    });
    if (outcome == null) return;

    final messenger = ScaffoldMessenger.of(this.context);
    messenger.hideCurrentSnackBar();
    final l = this.context.l10n;
    final text = outcome.failed.isEmpty
        ? outcome.renamed > 0
              ? l.libraryRenamedCount(outcome.renamed)
              : l.libraryNothingToRename
        : outcome.renamed > 0
        ? l.libraryRenamedWithFailures(outcome.renamed, outcome.failed.length)
        : l.libraryRenameFailedCount(outcome.failed.length);
    messenger.showSnackBar(SnackBar(content: Text(text)));
  }

  /// Why a batch transcription must not start here, checked by the toolbar
  /// entry and again by [_runTranscribeSelected]: the retry SnackBar outlives
  /// its batch and reaches the latter directly, for example while a local
  /// batch delete still runs.
  bool _transcribeBlocked(RecorderController controller) =>
      _mutationInFlight ||
      _renameBusy(controller) ||
      controller.batchTranscriptionActive ||
      controller.localTranscription.value != null;

  /// Collects the effective local selection in visible list order (plus any
  /// selections hidden by the current search) and starts serial batch offline
  /// transcription. Prompts before overwriting when any selected item already
  /// has a transcript.
  Future<void> _transcribeSelected(BuildContext context) async {
    final controller = context.read<RecorderController>();
    if (_transcribeBlocked(controller)) return;

    final selected = <String>[
      for (final path in _visiblePaths(controller))
        if (_selected.contains(path) && _isSelectablePath(controller, path))
          path,
    ];
    for (final path in widget.paths) {
      if (_selected.contains(path) &&
          _isSelectablePath(controller, path) &&
          !selected.contains(path)) {
        selected.add(path);
      }
    }
    if (selected.isEmpty) return;

    var existingCount = 0;
    for (final path in selected) {
      if ((controller.transcriptForPath(path) ?? '').trim().isNotEmpty) {
        existingCount++;
      }
    }
    final missingCount = selected.length - existingCount;

    var overwriteExisting = false;
    if (existingCount > 0) {
      final l = context.l10n;
      final choice = await showDialog<bool>(
        context: context,
        builder: (dialogContext) {
          final dialogL = dialogContext.l10n;
          return AlertDialog(
            key: const ValueKey('local-batch-transcribe-dialog'),
            scrollable: true,
            title: Text(dialogL.libraryBatchTranscribeDialogTitle),
            content: Text(
              missingCount > 0
                  ? dialogL.libraryBatchTranscribeDialogBodyMixed(
                      selected.length,
                      existingCount,
                      missingCount,
                    )
                  : dialogL.libraryBatchTranscribeDialogBodyAllExisting(
                      selected.length,
                    ),
            ),
            actions: [
              TextButton(
                key: const ValueKey('local-batch-transcribe-cancel'),
                onPressed: () => Navigator.pop(dialogContext, null),
                child: Text(l.commonCancel),
              ),
              if (missingCount > 0) ...[
                OutlinedButton(
                  key: const ValueKey('local-batch-transcribe-overwrite'),
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: Text(
                    dialogL.libraryBatchTranscribeOverwriteAll(selected.length),
                  ),
                ),
                FilledButton(
                  key: const ValueKey('local-batch-transcribe-missing-only'),
                  onPressed: () => Navigator.pop(dialogContext, false),
                  child: Text(
                    dialogL.libraryBatchTranscribeMissingOnly(missingCount),
                  ),
                ),
              ] else
                FilledButton(
                  key: const ValueKey('local-batch-transcribe-overwrite'),
                  onPressed: () => Navigator.pop(dialogContext, true),
                  child: Text(
                    dialogL.libraryBatchTranscribeOverwriteAll(selected.length),
                  ),
                ),
            ],
          );
        },
      );
      if (choice == null || !mounted || !context.mounted) return;
      overwriteExisting = choice;
    }

    await _runTranscribeSelected(
      context,
      paths: selected,
      overwriteExisting: overwriteExisting,
    );
  }

  /// Keeps the local selection on the paths a batch still has to transcribe.
  void _retainPendingSelection(List<String> pending) {
    if (pending.isEmpty) {
      setState(() {
        _selected.clear();
        _selecting = false;
      });
    } else if (_selecting) {
      setState(() {
        _selected
          ..clear()
          ..addAll(pending);
      });
    }
  }

  /// Shows the destination-change prompt for one paused batch outcome.
  ///
  /// Returns true when the user chose to continue on the new destination and
  /// false for any cancel path. The dialog cannot be dismissed by a barrier
  /// tap, Escape, system back or a forced null result: only the two buttons
  /// decide.
  Future<bool> _confirmDestinationChange(
    BuildContext context,
    RecorderController controller,
    BatchTranscriptionOutcome outcome,
  ) async {
    final pending = controller.pendingTranscriptionApproval;
    final off = pending != null
        ? pending.destinationOff
        : outcome.destinationOff;
    final previous = pending != null
        ? pending.previousDestination
        : outcome.previousDestination;
    final next = pending != null
        ? pending.newDestination
        : outcome.newDestination;
    final count = outcome.remainingPaths.length;
    final proceed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        final l = dialogContext.l10n;
        final previousDescription = describeLocalTranscriptionDestination(
          l,
          previous,
          off: false,
        );
        final nextDescription = describeLocalTranscriptionDestination(
          l,
          next,
          off: off,
        );
        final settingsChanged =
            !off &&
            previous != null &&
            next != null &&
            previousDescription == nextDescription;
        final title = settingsChanged
            ? l.libraryAsrDestinationSettingsChangedTitle
            : l.libraryAsrDestinationChangedTitle;
        final body = settingsChanged
            ? l.libraryAsrDestinationSettingsChangedBody(
                previousDescription,
                describeLocalTranscriptionDestinationChange(
                  l,
                  previous,
                  next,
                ),
                count,
              )
            : l.libraryAsrDestinationChangedBody(
                previousDescription,
                nextDescription,
                count,
              );
        return PopScope(
          canPop: false,
          child: AlertDialog(
            key: const ValueKey('asr-destination-changed-dialog'),
            scrollable: true,
            title: Text(title),
            content: Text(body),
            actions: [
              TextButton(
                key: const ValueKey('asr-destination-cancel-remaining'),
                onPressed: () => Navigator.pop(dialogContext, false),
                child: Text(l.libraryAsrDestinationCancelRemaining),
              ),
              FilledButton(
                key: const ValueKey('asr-destination-continue'),
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(l.libraryAsrDestinationContinue),
              ),
            ],
          ),
        );
      },
    );
    return proceed == true;
  }

  Future<void> _runTranscribeSelected(
    BuildContext context, {
    required List<String> paths,
    required bool overwriteExisting,
  }) async {
    if (paths.isEmpty) return;
    final controller = context.read<RecorderController>();
    if (!mounted || _transcribeBlocked(controller)) return;
    // A stale terminal strip must not linger beside the new transcription;
    // the controller's active snapshot drives the strip from here.
    setState(() {
      _taskView = null;
      _deleteRetryPaths = const <String>{};
      _taskEpoch++;
    });
    var outcome = await controller.transcribeLocalExports(
      paths,
      overwriteExisting: overwriteExisting,
    );
    if (!mounted || !context.mounted) return;

    String withWarnings(BatchTranscriptionOutcome result, String base) {
      final l = context.l10n;
      var text = base;
      if (result.unpersisted > 0) {
        text = l.libraryBatchTranscribedSummaryJoin(
          text,
          l.libraryBatchTranscribedUnpersisted(result.unpersisted),
        );
      }
      if (result.keptExisting > 0) {
        text = l.libraryBatchTranscribedSummaryJoin(
          text,
          l.libraryBatchTranscribedKeptExisting(result.keptExisting),
        );
      }
      final notice = result.firstNotice?.trim();
      if (notice != null && notice.isNotEmpty) {
        text = l.libraryBatchTranscribedSummaryJoin(
          text,
          l.libraryBatchTranscribedPartialNotice(notice),
        );
      }
      return text;
    }

    // A paused batch keeps exactly its remaining work selected and shows the
    // destination prompt; no summary SnackBar or retry action appears until
    // the user decides. Continuing re-checks the destination and may prompt
    // again, so the loop is sequential.
    while (outcome.destinationChanged) {
      _retainPendingSelection(outcome.remainingPaths);
      final proceed = await _confirmDestinationChange(
        context,
        controller,
        outcome,
      );
      if (!mounted || !context.mounted) return;
      if (!proceed) {
        controller.cancelPendingTranscriptionDestination();
        setState(() {
          _selected.clear();
          _selecting = false;
        });
        final l = context.l10n;
        final messenger = ScaffoldMessenger.of(context);
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              withWarnings(
                outcome,
                l.libraryBatchTranscribeStoppedSummary(outcome.transcribed),
              ),
            ),
          ),
        );
        return;
      }
      final approved = await controller.approvePendingTranscriptionDestination();
      if (!mounted || !context.mounted) return;
      if (approved == null) {
        // Nothing is pending any more (for example the controller was
        // disposed); keep the remaining rows selected and show no summary.
        return;
      }
      outcome = approved;
    }

    final pending = outcome.remainingPaths;
    _retainPendingSelection(pending);

    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    String joinedWarnings(String base) => withWarnings(outcome, base);

    messenger.hideCurrentSnackBar();
    if (outcome.cancelled) {
      final base = outcome.failed.isNotEmpty
          ? l.libraryBatchTranscribeStoppedWithFailure(
              outcome.transcribed,
              outcome.failed.length,
              outcome.failed.first.reason,
            )
          : l.libraryBatchTranscribeStoppedSummary(outcome.transcribed);
      messenger.showSnackBar(SnackBar(content: Text(joinedWarnings(base))));
      return;
    }

    final hasSkipped = outcome.skipped > 0;
    final hasPending = pending.isNotEmpty;
    final base = hasSkipped && hasPending
        ? l.libraryBatchTranscribedSkippedPending(
            outcome.transcribed,
            outcome.skipped,
            pending.length,
          )
        : hasSkipped
        ? l.libraryBatchTranscribedSkipped(
            outcome.transcribed,
            outcome.skipped,
          )
        : hasPending
        ? l.libraryBatchTranscribedPending(
            outcome.transcribed,
            pending.length,
          )
        : l.libraryBatchTranscribedCount(outcome.transcribed);
    messenger.showSnackBar(
      SnackBar(
        content: Text(joinedWarnings(base)),
        action: pending.isEmpty
            ? null
            : SnackBarAction(
                label: l.libraryRetryUnfinished,
                onPressed: () {
                  if (!mounted) return;
                  _runTranscribeSelected(
                    this.context,
                    paths: pending,
                    overwriteExisting: overwriteExisting,
                  );
                },
              ),
      ),
    );
  }

  /// Pull-to-refresh for the local list.
  ///
  /// A failed reload keeps [widget.paths] (the controller never replaces the
  /// rows on error). The failure is reported by the persistent strip above the
  /// list (key `local-list-stale`), not by a one-shot SnackBar: a cached,
  /// non-empty list that failed to reload must keep saying so until a reload
  /// succeeds. The empty list keeps its own retryable failure hint instead.
  /// The strip's retry and the pull both re-run this path; nothing retries
  /// automatically.
  Future<void> _refreshLocalList() async {
    final controller = context.read<RecorderController>();
    setState(() => _retryingLocal = true);
    try {
      await controller.refreshLocalFiles();
    } finally {
      if (mounted) setState(() => _retryingLocal = false);
    }
  }

  KeyEventResult _handleListKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) {
      return KeyEventResult.ignored;
    }
    if (_focusIsInEditable()) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final key = event.logicalKey;
    final c = context.read<RecorderController>();
    if (key == LogicalKeyboardKey.escape) {
      if (_selecting && !_saving && !_deleting && !c.batchTranscriptionActive) {
        _toggleSelecting();
      }
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete ||
        key == LogicalKeyboardKey.backspace) {
      if (_selecting &&
          !_saving &&
          !_deleting &&
          !_renaming &&
          !c.batchTranscriptionActive) {
        final filtered = _visiblePaths(c);
        final availablePaths = widget.paths.toSet();
        final effectiveSelected = _effectiveSelected(
          c,
          availablePaths: availablePaths,
        );
        final visiblePaths = widget.query.isNotEmpty
            ? filtered.toSet()
            : const <String>{};
        final hiddenSelectedCount = widget.query.isNotEmpty
            ? effectiveSelected
                  .where((path) => !visiblePaths.contains(path))
                  .length
            : 0;
        if (effectiveSelected.isNotEmpty) {
          unawaited(
            _deleteSelected(
              context,
              selected: effectiveSelected,
              hiddenCount: hiddenSelectedCount,
            ),
          );
        }
      }
      return KeyEventResult.handled;
    }
    if (keyboard.isMetaPressed && key == LogicalKeyboardKey.keyA) {
      if (!_saving && !_deleting && !c.batchTranscriptionActive) {
        final filtered = _visiblePaths(c);
        final selectablePaths = <String>[
          for (final path in filtered)
            if (_isSelectablePath(c, path)) path,
        ];
        if (selectablePaths.isNotEmpty) {
          setState(() {
            _selecting = true;
            _selected
              ..clear()
              ..addAll(selectablePaths);
          });
        }
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.watch<RecorderController>();
    final l = context.l10n;
    bool selectable(String path) => _isSelectablePath(c, path);
    // Never mutate `_selected` in build. Locked/stale rows are filtered into a
    // derived set used for the count and every batch action; when a lock
    // clears, the row becomes selected again.
    //
    // Every selection-derived scan is gated on `_selecting`: the normal
    // (non-selecting) list should not pay recordingView/allocations for rows
    // the user is not acting on.
    final selecting = _selecting;
    final availablePaths = selecting ? widget.paths.toSet() : const <String>{};
    final effectiveSelected = selecting
        ? _effectiveSelected(c, availablePaths: availablePaths)
        : const <String>{};
    final filtered = _visiblePaths(c);
    final selectablePaths = selecting
        ? <String>[
            for (final path in filtered)
              if (selectable(path)) path,
          ]
        : const <String>[];
    final hasLockedSelection =
        selecting &&
        _selected.any(
          (path) => availablePaths.contains(path) && !selectable(path),
        );
    final batchTranscribing = c.batchTranscriptionActive;
    final renameDisabled =
        _saving ||
        _deleting ||
        _renaming ||
        batchTranscribing ||
        _renameBusy(c) ||
        effectiveSelected.isEmpty ||
        hasLockedSelection;
    final transcribeDisabled =
        _saving ||
        _deleting ||
        _renaming ||
        batchTranscribing ||
        _renameBusy(c) ||
        c.localTranscription.value != null ||
        effectiveSelected.isEmpty ||
        hasLockedSelection;
    // The row context menu mirrors the batch toolbar: any export/download/
    // auto-transfer/batch-transcription window closes the mutating entries
    // before the controller guard would reject them after confirmation.
    final rowMenuBusy =
        _mutationInFlight || _renameBusy(c) || batchTranscribing;
    // §8.5: selections hidden by the current query stay selected; surface how
    // many of them the batch actions will still include.
    final visiblePaths = selecting && widget.query.isNotEmpty
        ? filtered.toSet()
        : const <String>{};
    final hiddenSelectedCount = selecting && widget.query.isNotEmpty
        ? effectiveSelected.where((path) => !visiblePaths.contains(path)).length
        : 0;
    final task = _taskFor(c);
    return LayoutBuilder(
      builder: (context, constraints) {
        // The pinned strip claims its measured height plus the slot padding
        // before the chrome and list budgets are split. A tall strip clamps
        // to the viewport and scrolls inside its slot.
        final stripNatural = task == null
            ? 0.0
            : BatchTaskStrip.heightFor(
                    context,
                    task,
                    maxWidth: constraints.maxWidth,
                  ) +
                  2 * AppSpacing.xs;
        final stripBlock = constraints.maxHeight.isFinite
            ? math.min(stripNatural, constraints.maxHeight)
            : stripNatural;
        final chromeMax = constraints.maxHeight.isFinite
            ? math.max(0.0, constraints.maxHeight - stripBlock)
            : double.infinity;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: chromeMax),
              child: SingleChildScrollView(
                key: const ValueKey('local-header-scroll'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _RecordingSearchBar(
                      fieldKey: const ValueKey('local-recording-search'),
                      boxKey: const ValueKey('local-recording-search-box'),
                      sortKey: const ValueKey('local-recording-sort'),
                      selectKey: const ValueKey('local-select-toggle'),
                      hint: l.librarySearchLocalHint,
                      controller: widget.searchController,
                      focusNode: widget.searchFocusNode,
                      sort: widget.sort,
                      selecting: _selecting,
                      batchTaskActive: task?.isActive ?? false,
                      // Leaving selection never cancels a running task; only entering it
                      // is closed while the list is busy.
                      onToggleSelecting:
                          _saving ||
                              (!_selecting && (_deleting || batchTranscribing))
                          ? null
                          : _toggleSelecting,
                      onQueryChanged: widget.onQueryChanged,
                      onSortChanged: widget.onSortChanged,
                      onClear: _clearSearch,
                    ),
                    // §D9: the selection bar is the row *below* the search field, so the
                    // field never moves when selection mode is entered or left.
                    if (_selecting) ...[
                      const SizedBox(height: AppSpacing.xs),
                      _SelectionToolbar(
                        count: effectiveSelected.length,
                        allSelected:
                            selectablePaths.isNotEmpty &&
                            selectablePaths.every(effectiveSelected.contains),
                        saving: _saving,
                        saveLabel: _saving
                            ? l.librarySavingLabel
                            : l.librarySaveSelected,
                        showTranscribe: c.asrConfigured,
                        transcribing: batchTranscribing,
                        onTranscribe: transcribeDisabled
                            ? null
                            : () => _transcribeSelected(context),
                        showRename: true,
                        onRename: renameDisabled
                            ? null
                            : () => _renameSelected(context),
                        onSelectAll:
                            _saving ||
                                _deleting ||
                                batchTranscribing ||
                                selectablePaths.isEmpty
                            ? null
                            : () => setState(() {
                                _selected
                                  ..clear()
                                  ..addAll(selectablePaths);
                              }),
                        onClear:
                            _saving ||
                                _deleting ||
                                batchTranscribing ||
                                _selected.isEmpty
                            ? null
                            : () => setState(_selected.clear),
                        onCancel: _saving || _deleting || batchTranscribing
                            ? null
                            : _toggleSelecting,
                        onSave:
                            effectiveSelected.isEmpty ||
                                _saving ||
                                _deleting ||
                                _renaming ||
                                batchTranscribing
                            ? null
                            : () => _saveSelected(context, effectiveSelected),
                        onDelete:
                            effectiveSelected.isEmpty ||
                                _saving ||
                                _deleting ||
                                _renaming ||
                                batchTranscribing
                            ? null
                            : () => _deleteSelected(
                                context,
                                selected: effectiveSelected,
                                hiddenCount: hiddenSelectedCount,
                              ),
                        deleting: _deleting,
                      ),
                    ],
                    if (_selecting && hiddenSelectedCount > 0) ...[
                      const SizedBox(height: AppSpacing.xs),
                      _HiddenSelectionHint(
                        key: const ValueKey('local-hidden-selection'),
                        count: hiddenSelectedCount,
                      ),
                    ],
                    if ((c.localLibraryLoadFailed || _retryingLocal) &&
                        widget.paths.isNotEmpty) ...[
                      const SizedBox(height: AppSpacing.xs),
                      _LibraryStaleStrip(
                        stripKey: const ValueKey('local-list-stale'),
                        failureText: l.libraryLocalListStale,
                        retryingText: l.libraryReloadingLocalList,
                        retryKey: const ValueKey('retry-local-list-stale'),
                        retrying: _retryingLocal,
                        onRetry: _refreshLocalList,
                      ),
                    ],
                    if (task == null) const SizedBox(height: AppSpacing.xs),
                  ],
                ),
              ),
            ),
            if (task != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    maxHeight: math.max(0.0, stripBlock - 2 * AppSpacing.xs),
                  ),
                  child: SingleChildScrollView(child: _buildStrip(c, task)),
                ),
              ),
            Expanded(
              child: Focus(
                focusNode: _listFocusNode,
                canRequestFocus: true,
                skipTraversal: true,
                onKeyEvent: _handleListKey,
                child: _RefreshArea(
                  refreshKey: const ValueKey('local-recordings-refresh'),
                  onRefresh: _refreshLocalList,
                  notificationPredicate: (notification) =>
                      !_selecting &&
                      !_saving &&
                      !_deleting &&
                      !batchTranscribing &&
                      !c.isLiveSession &&
                      !c.recordingPaused &&
                      !c.isExporting &&
                      !c.needsWifiJoin &&
                      notification.depth == 0 &&
                      notification.metrics.axis == Axis.vertical,
                  child: widget.paths.isEmpty && c.localFilesLoading
                      ? _LoadingHint(
                          key: const ValueKey('local-list-loading'),
                          label: l.libraryLoadingLocal,
                        )
                      : widget.paths.isEmpty && c.localLibraryLoadFailed
                      ? _ScrollableHint(
                          hint: _Hint(
                            icon: Icons.error_outline_rounded,
                            title: l.libraryLocalLoadFailedTitle,
                            body: l.libraryLocalLoadFailedBody,
                            action: TextButton(
                              key: const ValueKey('retry-local-list'),
                              onPressed: c.refreshLocalFiles,
                              child: Text(l.libraryRetry),
                            ),
                          ),
                        )
                      : widget.paths.isEmpty
                      ? _ScrollableHint(
                          hint: _Hint(
                            icon: Icons.folder_open_rounded,
                            title: l.libraryLocalEmptyTitle,
                            body: l.libraryLocalEmptyBody,
                            action: Wrap(
                              alignment: WrapAlignment.center,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              spacing: AppSpacing.xs,
                              runSpacing: AppSpacing.xxs,
                              children: [
                                FilledButton.icon(
                                  key: const ValueKey('empty-start-record'),
                                  onPressed: c.canStartRecording
                                      ? c.startRecord
                                      : null,
                                  icon: const Icon(
                                    Icons.fiber_manual_record_rounded,
                                    size: 14,
                                  ),
                                  label: Text(l.menuStartRecording),
                                  style: FilledButton.styleFrom(
                                    minimumSize: const Size(
                                      0,
                                      AppLayout.controlMd,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppSpacing.md,
                                    ),
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    backgroundColor: context.appColors.record,
                                    foregroundColor: context.appColors.onRecord,
                                    disabledBackgroundColor:
                                        context.appColors.surfaceAlt,
                                    disabledForegroundColor:
                                        context.appColors.textMuted,
                                    textStyle: AppType.button.copyWith(
                                      color: context.appColors.onRecord,
                                    ),
                                  ),
                                ),
                                TextButton(
                                  key: const ValueKey('empty-show-device'),
                                  onPressed: widget.onShowDeviceTab,
                                  style: TextButton.styleFrom(
                                    minimumSize: const Size(
                                      0,
                                      AppLayout.controlMd,
                                    ),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: AppSpacing.sm,
                                    ),
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                    textStyle: AppType.metaAction.copyWith(
                                      color: context.appColors.accent,
                                    ),
                                  ),
                                  child: Text(l.libraryViewDeviceTab),
                                ),
                              ],
                            ),
                          ),
                        )
                      : filtered.isEmpty
                      ? _ScrollableHint(
                          hint: _Hint(
                            icon: Icons.search_off_rounded,
                            title: l.libraryNoMatchesTitle,
                            body: l.libraryNoMatchesBody,
                            action: TextButton(
                              key: const ValueKey('clear-local-search'),
                              onPressed: _clearSearch,
                              child: Text(l.libraryClearSearch),
                            ),
                          ),
                        )
                      : ListView.separated(
                          physics: const AlwaysScrollableScrollPhysics(),
                          key: const PageStorageKey('local-recordings-scroll'),
                          padding: const EdgeInsets.only(bottom: 20),
                          itemCount: filtered.length,
                          separatorBuilder: (context, i) {
                            bool highlighted(int index) {
                              final path = filtered[index];
                              return effectiveSelected.contains(path) ||
                                  (!_selecting && _isHighlighted(c, path));
                            }
                            return _RecordingDivider(
                              hidden: highlighted(i) || highlighted(i + 1),
                            );
                          },
                          itemBuilder: (context, i) {
                            final path = filtered[i];
                            final canSelect = selectable(path);
                            final transcribingHere =
                                c.localTranscriptionFor(path) != null;
                            return _LocalExportCard(
                              path: path,
                              selecting: _selecting,
                              selected: effectiveSelected.contains(path),
                              current: _isHighlighted(c, path),
                              onSelect: widget.onSelect,
                              onSelectRow: !canSelect
                                  ? null
                                  : () => _selectRow(path),
                              // Rename/delete are blocked while this row's bytes are
                              // being uploaded; share and playback stay available.
                              onRename: (rowMenuBusy || transcribingHere)
                                  ? null
                                  : () => _renameOne(context, path),
                              onTranscribe: rowMenuBusy
                                  ? null
                                  : () => _transcribeOne(context, path),
                              onCancelTranscribe: () =>
                                  c.cancelLocalTranscription(),
                              onShare: rowMenuBusy
                                  ? null
                                  : (origin) =>
                                        _shareOne(context, path, origin),
                              onDelete: (rowMenuBusy || transcribingHere)
                                  ? null
                                  : () => _deleteOne(context, path),
                              onRevealInFinder: widget.revealInFinder,
                              onSelected:
                                  _saving ||
                                      _deleting ||
                                      batchTranscribing ||
                                      !canSelect
                                  ? null
                                  : () => setState(() {
                                      if (!_selected.add(path)) {
                                        _selected.remove(path);
                                      }
                                    }),
                              onLongPress:
                                  _saving ||
                                      _deleting ||
                                      batchTranscribing ||
                                      !canSelect
                                  ? null
                                  : () {
                                      HapticFeedback.selectionClick();
                                      setState(() {
                                        _selecting = true;
                                        _selected.add(path);
                                      });
                                    },
                            );
                          },
                        ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
