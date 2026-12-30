part of '../files_screen.dart';

class _DeviceFilesTab extends StatefulWidget {
  const _DeviceFilesTab({
    super.key,
    required this.busy,
    required this.query,
    required this.sort,
    required this.searchController,
    required this.onQueryChanged,
    required this.onSortChanged,
    this.searchFocusNode,
    this.onSelect,
    this.onShowLocalTab,
    this.highlightFileId,
  });

  final bool busy;
  final String query;
  final RecordingSort sort;
  final TextEditingController searchController;
  final FocusNode? searchFocusNode;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<RecordingSort> onSortChanged;

  /// See [_LocalExportsTab.highlightFileId].
  final int? highlightFileId;

  /// See [_LocalExportsTab.onSelect].
  final ValueChanged<RecordingReference>? onSelect;

  /// Switches the library to the local exports tab (result sheet footer).
  final VoidCallback? onShowLocalTab;

  @override
  State<_DeviceFilesTab> createState() => _DeviceFilesTabState();
}

class _DeviceFilesTabState extends State<_DeviceFilesTab>
    with AutomaticKeepAliveClientMixin {
  /// True between the start and the end of [refreshDeviceFiles] so the stale
  /// strip can say「正在重新读取设备列表…」without the controller's failure flag
  /// flickering off at the entry of a retry.
  bool _retryingDevice = false;
  BatchTaskView? _taskView;
  Set<int> _deleteRetryIds = const <int>{};
  int _taskEpoch = 0;
  final FocusNode _listFocusNode = FocusNode(
    debugLabel: 'device-recordings-list',
  );

  @override
  bool get wantKeepAlive => true;

  @override
  void dispose() {
    _listFocusNode.dispose();
    super.dispose();
  }

  /// Drops keyboard focus from this tab's list and rows when the tab hides.
  void unfocusList() {
    if (_listFocusNode.hasFocus) _listFocusNode.unfocus();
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
      if (c.selecting && !widget.busy) c.toggleSelecting();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete ||
        key == LogicalKeyboardKey.backspace) {
      if (c.selecting) {
        final filtered = FileLibrary.deviceFiles(
          files: c.files,
          query: widget.query,
          sort: widget.sort,
        );
        final visibleIds = widget.query.isNotEmpty
            ? filtered.map((file) => file.fileId).toSet()
            : const <int>{};
        final hiddenSelectedCount = widget.query.isNotEmpty
            ? c.selectedFileIds.where((id) => !visibleIds.contains(id)).length
            : 0;
        final deleting = c.deletingDeviceFileIds.isNotEmpty;
        final unknownTake = c.deviceTakeMayBeOpen;
        final batchExportBlocked =
            widget.busy || c.fileProcessingBusy || unknownTake;
        final selectedLocked = c.selectedFileIds.any(
          (id) => !c.canDeleteDeviceFile(id),
        );
        if (!batchExportBlocked &&
            !selectedLocked &&
            c.selectedFileIds.isNotEmpty &&
            !deleting) {
          unawaited(
            _deleteSelected(context, c, hiddenCount: hiddenSelectedCount),
          );
        }
      }
      return KeyEventResult.handled;
    }
    if (keyboard.isMetaPressed && key == LogicalKeyboardKey.keyA) {
      if (!widget.busy) {
        final filtered = FileLibrary.deviceFiles(
          files: c.files,
          query: widget.query,
          sort: widget.sort,
        );
        final selectableIds = <int>[
          for (final file in filtered)
            if (!c
                .recordingView(RecordingReference(fileId: file.fileId))
                .audioLocked)
              file.fileId,
        ];
        if (selectableIds.isNotEmpty) {
          c.selectFiles(selectableIds);
        }
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// Mirrors the controller's suppression gate in [refreshDeviceFiles].
  ///
  /// A suppressed refresh returns without emitting progress; the strip must
  /// therefore disable its 重试 and say why instead of leaving an enabled
  /// button that can never send a request.
  static bool _refreshSuppressed(RecorderController c) =>
      c.isExporting ||
      c.needsWifiJoin ||
      c.downloadingFileId != null ||
      // The batch reserves the link before `phase` turns busy.
      c.bleBatchDownloadActive ||
      c.phase == AppPhase.busy ||
      c.phase == AppPhase.connecting;

  /// Pull-to-refresh and the stale strip's retry share one path.
  ///
  /// A failed reload keeps `c.files` (the controller never replaces the rows
  /// on error). The failure is reported by the persistent strip above the
  /// list, not by a one-shot SnackBar: a cached, non-empty list that failed to
  /// reload must keep saying so until a reload succeeds. The empty list keeps
  /// its own retryable failure hint instead. Nothing retries automatically.
  Future<void> _refreshDeviceList() async {
    final controller = context.read<RecorderController>();
    if (_refreshSuppressed(controller)) {
      // A pull can still reach here even though the strip's button is
      // disabled; explain instead of silently doing nothing.
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
        SnackBar(content: Text(context.l10n.libraryRefreshBlockedExporting)),
      );
      return;
    }
    setState(() => _retryingDevice = true);
    try {
      await controller.refreshDeviceFiles();
    } finally {
      if (mounted) setState(() => _retryingDevice = false);
    }
  }

  /// Outcome of the tab-owned state, with an active controller task of an owned
  /// kind overlaid ahead of it.
  BatchTaskView? _taskFor(RecorderController c) {
    final view = resolveBatchTaskView(
      owned: _taskView,
      controllerTask: c.batchTask,
      kinds: const <BatchTaskKind>{
        BatchTaskKind.deviceDelete,
        BatchTaskKind.bleDownload,
      },
      runEpoch: _taskEpoch,
    );
    if (view == null) return null;
    if (view.kind == BatchTaskKind.deviceDelete && view.isTerminal) {
      final liveIds = c.files.map((file) => file.fileId).toSet();
      return view.copyWith(
        canRetry: c.connected && _deleteRetryIds.any(liveIds.contains),
      );
    }
    return view.copyWith(canRetry: false);
  }

  /// Drops the tab-owned strip state and its retry snapshot.
  void _clearTask() {
    if (!mounted) return;
    setState(() {
      _taskView = null;
      _deleteRetryIds = const <int>{};
    });
  }

  Widget _buildStrip(RecorderController controller, BatchTaskView task) {
    final isDelete = task.kind == BatchTaskKind.deviceDelete;
    return BatchTaskStrip(
      key: ValueKey(
        isDelete ? 'device-delete-task-strip' : 'device-download-progress',
      ),
      view: task,
      onStop: task.kind == BatchTaskKind.bleDownload
          ? controller.cancelBleBatchDownload
          : null,
      onRetry: task.canRetry && task.isTerminal && isDelete
          ? () =>
                _runBatchDelete(context, controller, retryIds: _deleteRetryIds)
          : null,
      onDismiss: _clearTask,
      onAutoDismiss: task.isTerminal ? _clearTask : null,
    );
  }

  Future<void> _deleteSelected(
    BuildContext context,
    RecorderController controller, {
    required int hiddenCount,
  }) async {
    if (controller.selectedFileIds.isEmpty) return;
    final selectedIds = controller.selectedFileIds.toList(growable: false);
    final count = selectedIds.length;
    final missingLocalCount = selectedIds
        .where((id) => !controller.hasLocalExportCopyFresh(id))
        .length;
    final localCount = count - missingLocalCount;
    final l = context.l10n;
    final body = hiddenCount > 0
        ? l.libraryDeleteDeviceBatchBodyHidden(
            count,
            missingLocalCount,
            localCount,
            hiddenCount,
          )
        : l.libraryDeleteDeviceBatchBody(count, missingLocalCount, localCount);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l.libraryDeleteDeviceBatchTitle),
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
    if (confirmed != true || !context.mounted) return;
    await _runBatchDelete(context, controller);
  }

  /// Runs the already-confirmed batch delete and keeps its result in the
  /// pinned strip.
  ///
  /// The controller only removes confirmed ids from the selection, so a
  /// partial failure leaves the unconfirmed rows selected for this action.
  ///
  /// [retryIds] is the failure snapshot kept from the previous run. It is
  /// intersected with the device rows that still exist, so rows checked after
  /// the outcome appeared are never deleted by a retry. A null value means the
  /// first call, which uses the controller's current selection.
  Future<void> _runBatchDelete(
    BuildContext context,
    RecorderController controller, {
    Set<int>? retryIds,
  }) async {
    if (!mounted) return;
    List<int>? requested;
    if (retryIds != null) {
      final liveIds = controller.files.map((file) => file.fileId).toSet();
      requested = retryIds.where(liveIds.contains).toList(growable: false);
      if (requested.isEmpty) {
        setState(() {
          _taskView = null;
          _deleteRetryIds = const <int>{};
        });
        return;
      }
    }
    final epoch = ++_taskEpoch;
    setState(() {
      _taskView = BatchTaskView.preparing(
        BatchTaskKind.deviceDelete,
        runEpoch: epoch,
      );
      _deleteRetryIds = const <int>{};
    });
    final DeviceDeleteBatchOutcome outcome;
    try {
      outcome = requested == null
          ? await controller.deleteSelectedDeviceFilesConfirmed()
          : await controller.deleteDeviceFilesConfirmed(requested);
    } catch (error) {
      logAppError('device batch delete', error);
      if (mounted && context.mounted && epoch == _taskEpoch) {
        setState(() {
          _taskView = null;
          _deleteRetryIds = const <int>{};
        });
      }
      return;
    }
    if (outcome.deleted > 0 && controller.connected) {
      unawaited(controller.refreshDeviceStorageAfterDelete());
    }
    if (!mounted || !context.mounted || epoch != _taskEpoch) return;
    final summary = summarizeDeviceDeleteBatch(outcome);
    switch (summary.outcomeClass) {
      case BatchOutcomeClass.nothingToDo:
        setState(() {
          _taskView = null;
          _deleteRetryIds = const <int>{};
        });
      case BatchOutcomeClass.succeeded:
        setState(() {
          _taskView = BatchTaskView(
            kind: BatchTaskKind.deviceDelete,
            phase: BatchTaskPhase.succeeded,
            runEpoch: epoch,
            deleted: summary.deleted,
          );
          _deleteRetryIds = const <int>{};
        });
      case BatchOutcomeClass.partial:
        setState(() {
          _taskView = BatchTaskView(
            kind: BatchTaskKind.deviceDelete,
            phase: BatchTaskPhase.partial,
            runEpoch: epoch,
            deleted: summary.deleted,
            failed: summary.unconfirmed,
            canRetry: true,
          );
          _deleteRetryIds = outcome.failed.toSet();
        });
      case BatchOutcomeClass.failed:
        setState(() {
          _taskView = BatchTaskView(
            kind: BatchTaskKind.deviceDelete,
            phase: BatchTaskPhase.failed,
            runEpoch: epoch,
            deleted: summary.deleted,
            failed: summary.unconfirmed,
            failure: summary.dominantFailure,
            canRetry: true,
          );
          _deleteRetryIds = outcome.failed.toSet();
        });
    }
  }

  /// Confirm and run the serial BLE download for the current selection.
  ///
  /// [fileIds] is the retry target: only the previous `remainingIds`, with no
  /// second confirmation. The first call snapshots every selected row and then
  /// drops rows with an exact local copy, so a truncated file is still offered
  /// for download even though the cheap "has a local copy" check hides it from
  /// the Wi-Fi count.
  Future<void> _downloadSelectedOverBle(
    BuildContext context,
    RecorderController controller, {
    Iterable<int>? fileIds,
  }) async {
    final retry = fileIds != null;
    final initialSelection = controller.selectedFileIds.toSet();
    var ids = retry
        ? fileIds.toList(growable: false)
        : controller.selectedFiles
              .map((file) => file.fileId)
              .toList(growable: false);
    if (ids.isEmpty) return;
    if (!retry) {
      // The menu cannot await file lengths while building, so the decision is
      // made here with the controller's own exact completeness gate. Otherwise
      // a truncated local `.opus` would be treated as downloaded and the batch
      // entry could never repair it.
      final complete = <int>{};
      for (final id in ids) {
        if (await controller.hasCompleteLocalExportCopy(id)) complete.add(id);
      }
      ids = ids.where((id) => !complete.contains(id)).toList(growable: false);
      if (!context.mounted) return;
      // Reading exact file lengths takes an await per row; the user can change
      // the selection meanwhile. Never start a batch for rows they dropped.
      final stillSelected = controller.selectedFileIds;
      ids = ids.where(stillSelected.contains).toList(growable: false);
      final selectionChanged =
          stillSelected.length != initialSelection.length ||
          !stillSelected.containsAll(initialSelection);
      if (ids.isEmpty) {
        // A selection change can add a row that still needs downloading; do
        // not tell the user everything is local when the snapshot no longer
        // describes what is selected.
        if (selectionChanged) return;
        final messenger = ScaffoldMessenger.of(context);
        final l = context.l10n;
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(
          SnackBar(content: Text(l.libraryAllSelectedHaveLocalCopy)),
        );
        return;
      }
      final l = context.l10n;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          title: Text(l.libraryBleDownloadDialogTitle),
          content: Text(l.libraryBleDownloadDialogBody(ids.length)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: Text(l.commonCancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: Text(l.libraryStartDownload),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
    }

    if (!mounted) return;
    // A finished strip must not linger beside the new download: once the
    // controller publishes, its active snapshot drives the strip from here.
    // A task this tab is still showing owns the strip instead. The retry
    // SnackBar outlives its batch, so it can be tapped while a device delete
    // runs; the controller then refuses the download and the delete keeps its
    // result. A task of the local tab does not count: it never owned this
    // strip, and keeping a finished one under it would bring it back later.
    final showing = _taskFor(controller);
    if (showing == null || !showing.isActive) {
      setState(() {
        _taskView = null;
        _deleteRetryIds = const <int>{};
        _taskEpoch++;
      });
    }
    final outcome = await controller.downloadFilesOverBle(ids);
    if (!context.mounted) return;
    final pending = outcome.remainingIds;
    if (pending.isEmpty) {
      // All requested items are complete locally: leave selection mode.
      if (controller.selecting) controller.toggleSelecting();
    } else {
      // Failed / unstarted rows stay selected so the retry target is visible.
      // If the user left selection mode while the batch ran, do not reopen it.
      if (controller.selecting) controller.selectFiles(pending);
    }

    final messenger = ScaffoldMessenger.of(context);
    final l = context.l10n;
    messenger.hideCurrentSnackBar();
    if (outcome.cancelled) {
      // The user stopped the batch: it is neither a failure nor a list of
      // unfinished work. The remaining rows stay selected (above) so an
      // explicit retry is still possible, but no retry action is offered and
      // no "未完成" count is shown. Items that failed before the stop are
      // still named: the controller clears `errorMessage` for a cancelled
      // batch, so this SnackBar is the only place left to show them.
      final text = outcome.failed.isNotEmpty
          ? l.libraryBatchStoppedWithFailure(
              outcome.downloaded,
              outcome.failed.length,
              outcome.failed.first.reason,
            )
          : l.libraryBatchStoppedSummary(outcome.downloaded);
      messenger.showSnackBar(SnackBar(content: Text(text)));
      return;
    }
    final hasSkipped = outcome.skipped > 0;
    final hasPending = pending.isNotEmpty;
    final text = hasSkipped && hasPending
        ? l.libraryBatchDownloadedSkippedPending(
            outcome.downloaded,
            outcome.skipped,
            pending.length,
          )
        : hasSkipped
        ? l.libraryBatchDownloadedSkipped(outcome.downloaded, outcome.skipped)
        : hasPending
        ? l.libraryBatchDownloadedPending(outcome.downloaded, pending.length)
        : l.libraryBatchDownloadedCount(outcome.downloaded);
    messenger.showSnackBar(
      SnackBar(
        content: Text(text),
        action: pending.isEmpty
            ? null
            : SnackBarAction(
                label: l.libraryRetryUnfinished,
                onPressed: () {
                  if (!context.mounted) return;
                  _downloadSelectedOverBle(
                    context,
                    controller,
                    fileIds: pending,
                  );
                },
              ),
      ),
    );
  }

  /// UI mirror of the controller's batch guard, with a reason the menu shows
  /// when the item is disabled. The controller re-checks everything.
  ///
  /// [selectedCount] is the raw selection count: the exact "already complete"
  /// filter runs asynchronously when the action is taken, so a selection of
  /// truncated copies must not be disabled here.
  String? _bleDownloadBlockedReason(
    RecorderController c, {
    required bool busy,
    required bool unknownTake,
    required int selectedCount,
    required bool selectedLocked,
    required AppLocalizations l,
  }) {
    // Covers the whole run, including the preparation before the first item
    // publishes its [BatchProgress].
    if (c.bleBatchDownloadActive) return l.libraryBlockedBatchDownloading;
    if (unknownTake) return l.libraryBlockedTakeUnknown;
    if (selectedCount == 0) return l.libraryBlockedNoSelection;
    if (selectedLocked || c.fileProcessingBusy) {
      return l.libraryBlockedWaitForSave;
    }
    if (!c.connected) return l.libraryBlockedNotConnected;
    if (c.autoTransferActive ||
        c.activeBleDownloadFileId != null ||
        c.deletingDeviceFileIds.isNotEmpty ||
        c.isExporting ||
        c.isWifiExportSession) {
      return l.libraryBlockedTransferBusy;
    }
    if (!c.canDownloadOverBle || busy) return l.libraryBlockedTransferBusy;
    return null;
  }

  /// Single-row delete: always confirm, and spell out the irreversible loss
  /// when there is no local copy. The row is never removed optimistically —
  /// [RecorderController.deleteDeviceFileConfirmed] only reports success after
  /// the device ACKs or a fresh list omits the file.
  Future<void> _deleteOne(
    BuildContext context,
    RecorderController controller,
    OfflineFileEntry file,
  ) async {
    // Read at open time with a forced re-read (no cached WAV header): a
    // background auto-export may have registered a local copy since this row
    // was built, and a conversion may have changed it. The exactness rule is
    // the same one the delete path uses.
    final hasLocal = controller.hasLocalExportCopyFresh(file.fileId);
    final l = context.l10n;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(l.libraryDeleteDeviceSingleTitle),
        content: Text(
          hasLocal
              ? l.libraryDeleteDeviceSingleHasLocalBody
              : l.libraryDeleteDeviceSingleNoLocalBody,
        ),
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
    if (confirmed != true || !context.mounted) return;

    final outcome = await controller.deleteDeviceFileConfirmed(file.fileId);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          outcome.deleted
              ? l.libraryDeletedDeviceSingle
              : l.libraryDeleteDeviceUnconfirmed,
        ),
      ),
    );
  }

  /// Single-row "Download & transcribe" (or "Transcribe" when already local)
  /// from the device row context menu. Asks before overwriting an existing
  /// transcript when a local copy is already present.
  Future<void> _downloadAndTranscribeOne(
    BuildContext context,
    RecorderController controller,
    OfflineFileEntry file, {
    required bool hasLocal,
  }) async {
    final l = context.l10n;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (hasLocal) {
      final view = controller.recordingView(
        RecordingReference(
          fileId: file.fileId,
          path: controller.localPathFor(file.fileId),
        ),
      );
      if (view.text.trim().isNotEmpty) {
        final confirmed = await confirmLocalTranscribe(context);
        if (!context.mounted || !confirmed) return;
      }
    }
    final outcome = await controller.downloadAndTranscribeDeviceFile(file);
    final text = outcome.message.isNotEmpty
        ? outcome.message
        : l.detailTranscribeCancelled;
    final activeMessenger =
        (context.mounted ? ScaffoldMessenger.maybeOf(context) : null) ??
        messenger;
    if (activeMessenger == null || !activeMessenger.mounted) return;
    activeMessenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  /// Live count for the non-current-tab indicator. Device selection is owned
  /// by the controller, so it survives this State being rebuilt or disposed.
  int get selectedCount {
    if (!mounted) return 0;
    final controller = context.read<RecorderController>();
    return controller.selecting ? controller.selectedFileIds.length : 0;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final c = context.watch<RecorderController>();
    final l = context.l10n;
    final task = _taskFor(c);
    final refreshSuppressed = _refreshSuppressed(c);
    // One bounded local-copy read per build: the same view answers the
    // download-all button (count + lock reason), the selection save count and
    // each row's state. The controller resolves candidates from memory, caps
    // the unresolved ones, and requests a background reconciliation outside
    // this frame when a row stays unknown. This is a build-local value —
    // never a cache across builds, and never delete/export evidence.
    final view = c.localCopyView();
    final downloadableCount = view.missingCount;
    final anyDownloadLocked = view.missingFiles.any(
      (file) =>
          c.recordingView(RecordingReference(fileId: file.fileId)).audioLocked,
    );
    final filtered = FileLibrary.deviceFiles(
      files: c.files,
      query: widget.query,
      sort: widget.sort,
    );
    // Every selection-derived scan is gated on selection mode (same rule as
    // the local tab): the normal list must not pay recordingView/lookups for
    // rows the user is not acting on.
    final selecting = c.selecting;
    // §8.5: the warning only counts this tab's selection; the controller keeps
    // hidden ids selected so batch actions still include them.
    final visibleIds = selecting && widget.query.isNotEmpty
        ? filtered.map((file) => file.fileId).toSet()
        : const <int>{};
    final hiddenSelectedCount = selecting && widget.query.isNotEmpty
        ? c.selectedFileIds.where((id) => !visibleIds.contains(id)).length
        : 0;
    final selectableIds = selecting
        ? filtered
              .where(
                (file) => !c
                    .recordingView(RecordingReference(fileId: file.fileId))
                    .audioLocked,
              )
              .map((file) => file.fileId)
              .toList()
        : const <int>[];
    // Same set and order as the old `selectedUnexportedFiles` (both are a
    // filter of `files`), without a second disk scan. Unknown rows are not
    // counted as downloadable; the reconciliation resolves them.
    final selectedDownloadableCount = selecting
        ? view.missingFiles
              .where((file) => c.selectedFileIds.contains(file.fileId))
              .length
        : 0;
    final selectedLocked =
        selecting && c.selectedFileIds.any((id) => !c.canDeleteDeviceFile(id));
    final deleting = c.deletingDeviceFileIds.isNotEmpty;
    // A "may still hold an App take" device cannot safely lose any row: the
    // controller does not know which file belongs to the unresolved take.
    // Batch exports carry the same risk (export also reads/unlocks the take),
    // so both fail closed.
    final unknownTake = c.deviceTakeMayBeOpen;
    // `fileProcessingBusy` closes every batch write. A single row that
    // is NOT part of the in-flight take keeps its own delete; the locked row
    // itself is disabled by its own `audioLocked`.
    final batchExportBlocked =
        widget.busy || c.fileProcessingBusy || unknownTake;
    // The BLE menu now submits every selected row and filters exact-complete
    // copies asynchronously, so its lock check covers all selected rows (a
    // truncated copy can still be locked by an in-flight take).
    final selectedFilesLocked =
        selecting &&
        c.selectedFiles.any(
          (file) => c
              .recordingView(
                RecordingReference(
                  fileId: file.fileId,
                  path: c.localPathFor(file.fileId),
                ),
              )
              .audioLocked,
        );
    final bleDownloadBlockedReason = _bleDownloadBlockedReason(
      c,
      busy: widget.busy,
      unknownTake: unknownTake,
      selectedCount: c.selectedFileIds.length,
      selectedLocked: selectedFilesLocked,
      l: l,
    );
    // 「通过 Wi-Fi 下载全部」 has no menu row to explain a disabled state, so
    // it carries its own reason. Derived separately from
    // [_bleDownloadBlockedReason]: the button does not need a selection.
    final downloadAllBlockedReason = !c.connected
        ? l.libraryBlockedNotConnected
        : unknownTake
        ? l.libraryBlockedTakeUnknown
        : anyDownloadLocked
        ? l.libraryBlockedWaitForSave
        : batchExportBlocked
        ? l.libraryBlockedTransferBusy
        : null;

    final headerChildren = <Widget>[
      if (unknownTake) ...[
        InlineBanner(
          key: const ValueKey('device-unknown-take-banner'),
          message: l.libraryUnknownTakeBanner,
          color: context.appColors.amber,
          icon: Icons.help_outline_rounded,
          maxLines: null,
        ),
        const SizedBox(height: 8),
      ],
      // The button is hidden while selecting, but its box stays in
      // the layout so the search row (and the whole list below it) never
      // moves when selection mode is entered or left.
      if (downloadableCount > 0) ...[
        Visibility(
          visible: !c.selecting,
          maintainSize: true,
          maintainAnimation: true,
          maintainState: true,
          child: ExcludeFocus(
            excluding: c.selecting,
            child: downloadAllBlockedReason == null
                ? OutlinedButton.icon(
                    onPressed: () => startWifiExport(
                      context,
                      c,
                      onViewLocalRecordings: widget.onShowLocalTab,
                    ),
                    icon: const Icon(Icons.wifi_rounded),
                    label: Text(l.libraryDownloadAllOverWifi),
                  )
                : Tooltip(
                    message: downloadAllBlockedReason,
                    child: OutlinedButton.icon(
                      onPressed: null,
                      icon: const Icon(Icons.wifi_rounded),
                      label: Text(l.libraryDownloadAllOverWifi),
                    ),
                  ),
          ),
        ),
        // Two stacked actions need their own breathing room; the button
        // must not sit flush against the search row below it.
        const SizedBox(height: AppSpacing.sm),
      ],
      _RecordingSearchBar(
        fieldKey: const ValueKey('device-recording-search'),
        boxKey: const ValueKey('device-recording-search-box'),
        sortKey: const ValueKey('device-recording-sort'),
        selectKey: const ValueKey('device-select-toggle'),
        hint: l.librarySearchDeviceHint,
        controller: widget.searchController,
        focusNode: widget.searchFocusNode,
        sort: widget.sort,
        selecting: c.selecting,
        batchTaskActive: task?.isActive ?? false,
        // §D9: the field must never leave selection mode unreachable. While
        // a transfer owns the link, 「完成」still exits an existing
        // selection; only *entering* selection is closed.
        onToggleSelecting: (widget.busy && !c.selecting)
            ? null
            : c.toggleSelecting,
        onQueryChanged: widget.onQueryChanged,
        onSortChanged: widget.onSortChanged,
        onClear: () {
          widget.searchController.clear();
          widget.onQueryChanged('');
        },
      ),
      // §D9: the selection bar sits below the search field, so the field
      // keeps its position when selection mode is entered or left.
      if (c.selecting && c.files.isNotEmpty) ...[
        const SizedBox(height: AppSpacing.xs),
        _SelectionToolbar(
          count: c.selectedFileIds.length,
          allSelected:
              selectableIds.isNotEmpty &&
              selectableIds.every(c.selectedFileIds.contains),
          saveLabel: selectedDownloadableCount == 0
              ? l.librarySelectedAlreadyDownloaded
              : l.libraryDownloadSelected,
          onSelectAll: widget.busy || selectableIds.isEmpty
              ? null
              : () => c.selectFiles(selectableIds),
          onClear: widget.busy || c.selectedFileIds.isEmpty
              ? null
              : c.clearSelection,
          onCancel: widget.busy ? null : c.toggleSelecting,
          onSave:
              batchExportBlocked ||
                  selectedLocked ||
                  selectedDownloadableCount == 0
              ? null
              : () => startWifiExport(
                  context,
                  c,
                  onViewLocalRecordings: widget.onShowLocalTab,
                ),
          showDownloadMenu: true,
          deleting: deleting,
          onBleDownload: bleDownloadBlockedReason == null
              ? () => _downloadSelectedOverBle(context, c)
              : null,
          bleDownloadDisabledReason: bleDownloadBlockedReason,
          onDelete:
              batchExportBlocked ||
                  selectedLocked ||
                  c.selectedFileIds.isEmpty ||
                  deleting
              ? null
              : () => _deleteSelected(
                  context,
                  c,
                  hiddenCount: hiddenSelectedCount,
                ),
        ),
      ],
      // A busy window disables the toolbar's own ✕; the strip names the exit
      // that still works instead of leaving selection mode stranded.
      if (c.selecting && widget.busy) ...[
        const SizedBox(height: AppSpacing.xs),
        Text(
          l.libraryDeviceSelectionBusyHint,
          key: const ValueKey('device-selection-busy-hint'),
          style: AppType.meta.copyWith(color: context.appColors.textSecondary),
        ),
      ],
      if (c.selecting && hiddenSelectedCount > 0) ...[
        const SizedBox(height: AppSpacing.xs),
        _HiddenSelectionHint(
          key: const ValueKey('device-hidden-selection'),
          count: hiddenSelectedCount,
        ),
      ],
      // The device list is cached across a failed refresh, so keep saying it
      // may be stale until a reload succeeds. Only the connected, non-empty
      // list gets the strip: the empty list has its own retryable failure
      // hint, and a disconnected tab must not render cached rows at all.
      if (c.connected &&
          c.files.isNotEmpty &&
          (c.deviceLibraryLoadFailed || _retryingDevice)) ...[
        const SizedBox(height: AppSpacing.xs),
        _LibraryStaleStrip(
          stripKey: const ValueKey('device-list-stale'),
          failureText: l.libraryDeviceListStale,
          retryingText: l.libraryReloadingDeviceList,
          retryKey: const ValueKey('retry-device-list-stale'),
          retrying: _retryingDevice,
          retryEnabled: !refreshSuppressed,
          blockedText: l.libraryDeviceListRefreshBlocked,
          onRetry: _refreshDeviceList,
        ),
      ],
      if (c.selecting || downloadableCount > 0)
        const SizedBox(height: AppSpacing.sm),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScaler = MediaQuery.textScalerOf(context);
        // Leave room for two wrapped lines of the hidden-selection hint
        // plus the trailing spacing below the header.
        final hintLine = textScaler.scale(AppType.secondary.fontSize!) *
            AppType.secondary.height!;
        final minHeaderViewport = math.max(
          math.max(40.0, textScaler.scale(13) + 28.0),
          (hintLine * 2 + AppSpacing.sm).ceil() + 1.0,
        );
        final deviceRowReserve =
            AppLayout.deviceRowHeight +
            (textScaler.scale(13) - 13).clamp(0.0, double.infinity) * 2;
        final rowsReserve = deviceRowReserve * 2 + 1;
        // The pinned strip claims its measured height plus the slot padding
        // from the viewport before the header and list budgets are split. A
        // tall strip clamps to the viewport and scrolls inside its slot.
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
        final available = constraints.maxHeight.isFinite
            ? math.max(0.0, constraints.maxHeight - stripBlock)
            : double.infinity;
        final deviceHeaderMaxHeight = constraints.maxHeight.isFinite
            ? math.min(
                available,
                math.max(minHeaderViewport, available - rowsReserve),
              )
            : minHeaderViewport + rowsReserve;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: deviceHeaderMaxHeight),
              child: SingleChildScrollView(
                key: const ValueKey('device-header-scroll'),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: headerChildren,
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
                  refreshKey: const ValueKey('device-recordings-refresh'),
                  onRefresh: _refreshDeviceList,
                  notificationPredicate: (notification) =>
                      c.connected &&
                      !widget.busy &&
                      !c.selecting &&
                      notification.depth == 0 &&
                      notification.metrics.axis == Axis.vertical,
                  child: !c.connected
                      ? _ScrollableHint(
                          hint: _Hint(
                            icon: Icons.link_off_rounded,
                            title: l.commonNoDeviceConnected,
                            body: l.libraryDeviceDisconnectedBody,
                            // Same contract as the device page: a scan is allowed
                            // while already scanning (the sheet restarts the ladder),
                            // but not while a connection is in flight.
                            action: FilledButton.icon(
                              key: const ValueKey('device-empty-scan'),
                              onPressed: c.phase == AppPhase.connecting
                                  ? null
                                  : () => showScanDevicesSheet(context),
                              icon: const Icon(Icons.radar_rounded, size: 14),
                              label: Text(l.libraryScanDevices),
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(0, AppLayout.controlMd),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: AppSpacing.md,
                                ),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                textStyle: AppType.button,
                              ),
                            ),
                          ),
                        )
                      : c.files.isEmpty && c.deviceFilesLoading
                      ? _LoadingHint(
                          key: ValueKey('device-list-loading'),
                          label: l.statusListingFiles,
                        )
                      : c.files.isEmpty && c.deviceLibraryLoadFailed
                      ? _ScrollableHint(
                          hint: _Hint(
                            icon: Icons.error_outline_rounded,
                            title: l.libraryDeviceLoadFailedTitle,
                            body: l.libraryDeviceLoadFailedBody,
                            action: TextButton(
                              key: const ValueKey('retry-device-list'),
                              onPressed: c.refreshDeviceFiles,
                              child: Text(l.libraryRetry),
                            ),
                          ),
                        )
                      : c.files.isEmpty
                      ? _ScrollableHint(
                          hint: _Hint(
                            icon: Icons.inbox_rounded,
                            title: l.libraryDeviceEmptyTitle,
                            body: l.libraryDeviceEmptyBody,
                            productImage:
                                'assets/product/d3200_device_white.webp',
                            action: TextButton(
                              key: const ValueKey('refresh-device-list'),
                              onPressed: c.refreshDeviceFiles,
                              style: TextButton.styleFrom(
                                minimumSize: const Size(0, AppLayout.controlMd),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: AppSpacing.sm,
                                ),
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                textStyle: AppType.button.copyWith(
                                  color: context.appColors.accent,
                                ),
                              ),
                              child: Text(l.libraryRefresh),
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
                              key: const ValueKey('clear-device-search'),
                              onPressed: () {
                                widget.searchController.clear();
                                widget.onQueryChanged('');
                              },
                              child: Text(l.libraryClearSearch),
                            ),
                          ),
                        )
                      : ListView.separated(
                          physics: const AlwaysScrollableScrollPhysics(),
                          key: const PageStorageKey('device-recordings-scroll'),
                          padding: const EdgeInsets.only(bottom: 20),
                          itemCount: filtered.length,
                          separatorBuilder: (context, i) {
                            bool highlighted(int index) {
                              final id = filtered[index].fileId;
                              return c.selectedFileIds.contains(id) ||
                                  (!c.selecting && widget.highlightFileId == id);
                            }
                            return _RecordingDivider(
                              hidden: highlighted(i) || highlighted(i + 1),
                            );
                          },
                          itemBuilder: (context, i) {
                            final f = filtered[i];
                            final selected = c.selectedFileIds.contains(
                              f.fileId,
                            );
                            // First-wins per id in `files` order is already
                            // baked into the view; see hasLocal semantics.
                            final status = view.statusFor(f.fileId);
                            final hasLocal = status == LocalCopyStatus.exact;
                            final missing = status == LocalCopyStatus.missing;
                            final downloading =
                                c.activeBleDownloadFileId == f.fileId;
                            final deletingFile = c.isDeletingDeviceFile(
                              f.fileId,
                            );
                            final localPath = c.localPathFor(f.fileId);
                            final locked = c
                                .recordingView(
                                  RecordingReference(
                                    fileId: f.fileId,
                                    path: localPath,
                                  ),
                                )
                                .audioLocked;
                            // A row whose local copy is still undecided gets
                            // neither a download nor a transcribe affordance
                            // until reconciliation; an exact copy can still be
                            // transcribed from its local file.
                            final canTranscribeDeviceRow =
                                !locked &&
                                !deletingFile &&
                                !downloading &&
                                !widget.busy &&
                                c.localTranscription.value == null &&
                                !c.batchTranscriptionActive &&
                                (hasLocal || (missing && c.canDownloadOverBle));
                            return _DeviceFileTile(
                              file: f,
                              localPath: localPath,
                              selecting: c.selecting,
                              selected: selected,
                              current:
                                  !c.selecting &&
                                  widget.highlightFileId == f.fileId,
                              locked: locked,
                              hasLocal: hasLocal,
                              downloading: downloading,
                              deleting: deletingFile,
                              onTap: c.selecting
                                  ? (widget.busy || locked
                                        ? null
                                        : () => c.toggleFileSelected(f.fileId))
                                  : widget.onSelect == null
                                  ? () => RecordingNavigation.open(
                                      context,
                                      RecordingReference(
                                        fileId: f.fileId,
                                        path: localPath,
                                      ),
                                    )
                                  : () => widget.onSelect!(
                                      RecordingReference(
                                        fileId: f.fileId,
                                        path: localPath,
                                      ),
                                    ),
                              onLongPress: widget.busy || locked
                                  ? null
                                  : () {
                                      HapticFeedback.selectionClick();
                                      if (!c.selecting) {
                                        c.selectOnly(f.fileId);
                                      } else if (!selected) {
                                        c.toggleFileSelected(f.fileId);
                                      }
                                    },
                              onSelectRow: widget.busy || locked
                                  ? null
                                  : () => c.selectOnly(f.fileId),
                              onToggleSelected: widget.busy || locked
                                  ? null
                                  : () => c.toggleFileSelected(f.fileId),
                              onExport:
                                  !c.canDownloadOverBle ||
                                      downloading ||
                                      !missing ||
                                      locked
                                  ? null
                                  : () => c.downloadFileOverBle(f),
                              showDownloadAndTranscribe: c.asrConfigured,
                              onDownloadAndTranscribe: canTranscribeDeviceRow
                                  ? () => _downloadAndTranscribeOne(
                                      context,
                                      c,
                                      f,
                                      hasLocal: hasLocal,
                                    )
                                  : null,
                              onCancelTranscribe: c.cancelLocalTranscription,
                              onCancelDownload:
                                  downloading && c.canCancelBleDownload
                                  ? c.cancelBleDownload
                                  : null,
                              onDelete:
                                  widget.busy ||
                                      !c.canDeleteDeviceFile(f.fileId)
                                  ? null
                                  : () => _deleteOne(context, c, f),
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
