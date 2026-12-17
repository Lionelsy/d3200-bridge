import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/semantics.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../platform/asr_local_transcription.dart';
import '../../protocol/models.dart';
import '../../state/export_catalog.dart';
import '../../state/file_library.dart';
import '../../state/recorder_controller.dart';
import '../../state/storage_summary.dart';
import '../../state/transcript_text.dart';
import '../home/auto_delete_notice.dart';
import '../recording_navigation.dart';
import '../recording_presentation.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../../wifi/wifi_export_service.dart';
import '../widgets/batch_rename_dialog.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/transcribe_confirm_dialog.dart';
import '../widgets/wav_cleanup_sheet.dart';
import '../widgets/widgets.dart';

/// On-device + local export file list (embedded in Home when not live recording).
///
/// Two tabs: **已导出** (local) and **设备端** (on-device inventory).
class FilesBody extends StatefulWidget {
  const FilesBody({
    super.key,
    this.padding = const EdgeInsets.fromLTRB(20, 8, 20, 0),
    this.onSelect,
    this.revealInFinder,
    this.highlightReference,
    this.headerNotice,
  });

  final EdgeInsets padding;

  /// Optional notice rendered at the top of the bounded header.
  ///
  /// Home uses this for A1's bridge cause. Keeping it inside
  /// `files-header-scroll` means the 45 % header budget (and the row reserve
  /// below) also applies to the notice; a bridge problem can no longer push
  /// the library list off a 720×560 window at 2× text.
  final Widget? headerNotice;

  /// Row that owns the detail pane in the wide/medium workbench.
  ///
  /// Rendered as a「当前详情」marker (accent bar + selected fill) in the
  /// non-selecting list, independent of multi-select. Null keeps the legacy
  /// look with no current-row marker.
  final RecordingReference? highlightReference;

  /// Wide/medium workbench selection hook.
  ///
  /// Null keeps the legacy behaviour (push a detail route from the row tap);
  /// a callback lets the Home three-pane update its detail pane in place.
  final ValueChanged<RecordingReference>? onSelect;

  /// Optional test seam for the local row's「在 Finder 中显示」action.
  ///
  /// Production leaves this null, so the menu runs `open -R` through
  /// [Process.run]. Widget tests inject a recorder to assert the action
  /// without actually launching Finder.
  final Future<void> Function(String path)? revealInFinder;

  /// Display cleanup: legacy `<end>` marker → newline (see [normalizeSttText]).
  static String cleanTranscript(String raw) => normalizeSttText(raw);

  static String formatDuration(Duration? duration) {
    if (duration == null) return '--:--';
    final seconds = duration.inSeconds;
    final hours = seconds ~/ 3600;
    final minutes = (seconds % 3600) ~/ 60;
    final remainingSeconds = seconds % 60;
    final minuteText = minutes.toString().padLeft(2, '0');
    final secondText = remainingSeconds.toString().padLeft(2, '0');
    return hours > 0
        ? '$hours:$minuteText:$secondText'
        : '$minuteText:$secondText';
  }

  @override
  State<FilesBody> createState() => _FilesBodyState();
}

class _FilesBodyState extends State<FilesBody>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;

  // Search/sort state lives above the TabBarView so switching tabs keeps it.
  final TextEditingController _localSearch = TextEditingController();
  final TextEditingController _deviceSearch = TextEditingController();

  // The nodes live above the tabs so switching tabs can drop focus from the
  // hidden search field.
  final FocusNode _localSearchFocus = FocusNode(
    debugLabel: 'local-library-search',
  );
  final FocusNode _deviceSearchFocus = FocusNode(
    debugLabel: 'device-library-search',
  );
  final GlobalKey<_LocalExportsTabState> _localTabKey =
      GlobalKey<_LocalExportsTabState>(debugLabel: 'local-exports-tab');
  final GlobalKey<_DeviceFilesTabState> _deviceTabKey =
      GlobalKey<_DeviceFilesTabState>(debugLabel: 'device-files-tab');
  String _localQuery = '';
  String _deviceQuery = '';
  RecordingSort _localSort = RecordingSort.newest;
  RecordingSort _deviceSort = RecordingSort.newest;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);
    _tabs.addListener(_handleTabChanged);
  }

  void _handleTabChanged() {
    // A hidden tab must not keep keyboard focus, otherwise typing would edit
    // a hidden search field or shortcut activation would act on hidden rows.
    // TabController updates `index` before notifying, so clear focus as soon
    // as the selection changes even while the page transition is animating.
    final inactiveSearch = _tabs.index == 0
        ? _deviceSearchFocus
        : _localSearchFocus;
    if (inactiveSearch.hasFocus) inactiveSearch.unfocus();
    if (_tabs.index == 0) {
      _deviceTabKey.currentState?.unfocusList();
    } else {
      _localTabKey.currentState?.unfocusList();
    }
    setState(() {});
  }

  @override
  void dispose() {
    _localSearchFocus.dispose();
    _deviceSearchFocus.dispose();
    _tabs.dispose();
    _localSearch.dispose();
    _deviceSearch.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final error = c.errorMessage;
    final exporting = c.isExporting || c.needsWifiJoin;
    // A single-row delete does not set `phase` in the old UI contract; the
    // deleting set keeps the toolbar and other rows disabled while its ACK /
    // confirmation list is in flight.
    // The auto transfer marks itself active before `phase` turns busy, and a
    // manual pull can already own the BLE link: both must close every delete
    // entry point in that window too. The batch sets the same flag before its
    // first await, while its `phase` notification may already have been
    // overridden by a link drop, so it is checked separately from `phase`.
    final busy =
        c.phase == AppPhase.busy ||
        exporting ||
        c.autoTransferActive ||
        c.bleBatchDownloadActive ||
        c.activeBleDownloadFileId != null ||
        c.deletingDeviceFileIds.isNotEmpty;
    final localPaths = c.exportedPaths.toList();
    final localCount = c.exportedPaths.length;
    final deviceCount = c.files.length;

    return Padding(
      padding: widget.padding,
      child: LayoutBuilder(
        builder: (context, constraints) {
          // The header can grow with a long error card, a wide export banner
          // and A1's bridge notice. Bound and scroll it so the fixed TabBar
          // and both lists stay reachable on short windows and at large text
          // scales.
          //
          // `45 %` alone is not enough once Home puts the bridge notice in
          // this header: at 720×560 with 2× text the banner + storage header
          // consumed the whole remainder and left zero full rows. Reserve the
          // TabBar, the in-list search/sort strip and two full local rows
          // first; the header gets whatever is left, never more than 45 %.
          final textScaler = MediaQuery.textScalerOf(context);
          final largeText = textScaler.scale(13) > 18;
          final tabBarReserve = largeText
              ? textScaler.scale(18) + 12
              : AppLayout.tabBarHeight;
          final rowReserve =
              AppLayout.localRowHeight +
              (textScaler.scale(13) - 13).clamp(0.0, double.infinity);
          final searchRow = math.max(
            40.0,
            textScaler.scale(13) * 19 / 13 +
                AppLayout.searchFieldVerticalPadding * 2,
          );
          final searchStripReserve = math.max(56.0, searchRow + AppSpacing.lg);
          final listReserve =
              tabBarReserve +
              AppSpacing.sm +
              searchStripReserve +
              rowReserve * 2;
          final headerMaxHeight = constraints.maxHeight.isFinite
              ? math.max(
                  0.0,
                  math.min(
                    constraints.maxHeight * 0.45,
                    constraints.maxHeight - listReserve,
                  ),
                )
              : double.infinity;
          // At the 720×560 minimum window the shell already spends 56 pt on
          // the bottom navigation. Collapse the two-line storage strip to one
          // row so the library still gets four full 72 pt rows; the policy
          // remains in Settings and the WAV action stays reachable.
          final compactStorage =
              constraints.maxHeight.isFinite &&
              constraints.maxHeight < 620 &&
              MediaQuery.textScalerOf(context).scale(13) <= 18;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: headerMaxHeight),
                child: SingleChildScrollView(
                  key: const ValueKey('files-header-scroll'),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // A1's bridge cause is part of this bounded header, not
                      // a second stack above the library.
                      if (widget.headerNotice != null) widget.headerNotice!,
                      // The error card goes before the auto-delete disclosure:
                      // the latter can be ~200 pt tall and would push a real
                      // failure below the fold of the header budget.
                      if (error != null) ...[
                        InlineBanner(
                          key: const ValueKey('files-error-banner'),
                          message: error,
                          maxLines: 3,
                          color: AppColors.danger,
                          onDismiss: () => c.clearError(error),
                          onDetails: () =>
                              _showFilesErrorDetails(context, error),
                        ),
                        const SizedBox(height: AppSpacing.sm),
                      ],
                      AutoDeleteNoticeBanner(controller: c),
                      if (c.hasPendingWifiExport)
                        _PendingExportBanner(controller: c)
                      else
                        _ExportBanner(controller: c),
                      const SizedBox(height: AppSpacing.xs),
                      _StorageOverviewCard(
                        controller: c,
                        compact: compactStorage,
                        onWavCleanupFinished: () {
                          final available = c.exportedPaths.toSet();
                          _localTabKey.currentState?.retainPaths(available);
                        },
                      ),
                      if (!compactStorage)
                        const SizedBox(height: AppSpacing.sm),
                    ],
                  ),
                ),
              ),
              _LibraryTabs(
                controller: _tabs,
                currentIndex: _tabs.index,
                localCount: localCount,
                deviceCount: deviceCount,
                localSelectedCount: _tabs.index == 0
                    ? 0
                    : _localTabKey.currentState?.selectedCount ?? 0,
                deviceSelectedCount: c.selecting ? c.selectedFileIds.length : 0,
              ),
              const SizedBox(height: AppSpacing.sm),
              Expanded(
                child: TabBarView(
                  controller: _tabs,
                  children: [
                    // ── 已导出（本地） ─────────────────────────────────
                    ExcludeFocus(
                      excluding: _tabs.index != 0,
                      child: _LocalExportsTab(
                        key: _localTabKey,
                        paths: localPaths,
                        query: _localQuery,
                        sort: _localSort,
                        searchController: _localSearch,
                        searchFocusNode: _localSearchFocus,
                        onQueryChanged: (value) =>
                            setState(() => _localQuery = value),
                        onSortChanged: (sort) =>
                            setState(() => _localSort = sort),
                        onShowDeviceTab: () => _tabs.animateTo(1),
                        onSelect: widget.onSelect,
                        revealInFinder: widget.revealInFinder,
                        highlightPath: widget.highlightReference?.path,
                        highlightFileId: widget.highlightReference?.fileId,
                      ),
                    ),
                    // ── 设备端 ────────────────────────────────────────
                    ExcludeFocus(
                      excluding: _tabs.index != 1,
                      child: _DeviceFilesTab(
                        key: _deviceTabKey,
                        busy: busy,
                        query: _deviceQuery,
                        sort: _deviceSort,
                        searchController: _deviceSearch,
                        searchFocusNode: _deviceSearchFocus,
                        onQueryChanged: (value) =>
                            setState(() => _deviceQuery = value),
                        onSortChanged: (sort) =>
                            setState(() => _deviceSort = sort),
                        onSelect: widget.onSelect,
                        highlightFileId: widget.highlightReference?.fileId,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _LibraryTabs extends StatelessWidget {
  const _LibraryTabs({
    required this.controller,
    required this.currentIndex,
    required this.localCount,
    required this.deviceCount,
    required this.localSelectedCount,
    required this.deviceSelectedCount,
  });

  final TabController controller;
  final int currentIndex;
  final int localCount;
  final int deviceCount;
  final int localSelectedCount;
  final int deviceSelectedCount;

  @override
  Widget build(BuildContext context) {
    // Keep the 36 pt segmented look at normal text sizes, but let the tabs
    // grow when large text would otherwise be clipped.
    final height = MediaQuery.textScalerOf(context).scale(13) > 18
        ? null
        : AppLayout.tabBarHeight;

    Widget tab({
      required String label,
      required Key indicatorKey,
      required bool current,
      required int selectedCount,
    }) {
      final showIndicator = !current && selectedCount > 0;
      return Tab(
        height: height,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // The existing `本地 (n)` / `设备端 (n)` text stays untouched; a
            // narrow window may ellipsize it instead of overflowing.
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (showIndicator) ...[
              const SizedBox(width: 4),
              _TabSelectionIndicator(key: indicatorKey, count: selectedCount),
            ],
          ],
        ),
      );
    }

    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: AppColors.border)),
      ),
      child: SizedBox(
        height: height,
        child: TabBar(
          controller: controller,
          dividerColor: Colors.transparent,
          dividerHeight: 0,
          indicator: const BoxDecoration(
            color: AppColors.accentSoft,
            borderRadius: AppRadius.controlBorder,
          ),
          indicatorSize: TabBarIndicatorSize.tab,
          indicatorPadding: const EdgeInsets.only(bottom: AppSpacing.xs),
          labelColor: AppColors.accent,
          unselectedLabelColor: AppColors.textSecondary,
          labelStyle: AppType.button,
          unselectedLabelStyle: AppType.button.copyWith(
            fontWeight: FontWeight.w500,
            color: AppColors.textSecondary,
          ),
          labelPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          tabs: [
            tab(
              label: localCount > 0 ? '本地 ($localCount)' : '本地',
              indicatorKey: const ValueKey('tab-local-selection-indicator'),
              current: currentIndex == 0,
              selectedCount: localSelectedCount,
            ),
            tab(
              label: deviceCount > 0 ? '设备端 ($deviceCount)' : '设备端',
              indicatorKey: const ValueKey('tab-device-selection-indicator'),
              current: currentIndex == 1,
              selectedCount: deviceSelectedCount,
            ),
          ],
        ),
      ),
    );
  }
}

/// §3.6 cross-tab selection hint: 16 pt count pill shown on the non-current
/// tab. It only reports the other side's selection; switching tabs leaves the
/// selection intact and never triggers a cross-tab action.
class _TabSelectionIndicator extends StatelessWidget {
  const _TabSelectionIndicator({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: '已选 $count 项',
      excludeSemantics: true,
      child: Container(
        constraints: const BoxConstraints(
          minWidth: AppLayout.selectionBadgeMinWidth,
        ),
        height: 16,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
        decoration: const BoxDecoration(
          color: AppColors.accentSoft,
          borderRadius: AppRadius.pillBorder,
        ),
        child: Text(
          '$count',
          maxLines: 1,
          // Keep the badge legible without letting a 2.0× system scale
          // overflow its pill; two-digit counts widen horizontally.
          textScaler: TextScaler.noScaling,
          style: const TextStyle(
            fontSize: 10,
            height: 1,
            fontWeight: FontWeight.w600,
            color: AppColors.accent,
          ),
        ),
      ),
    );
  }
}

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
    if (selected.isEmpty || _mutationInFlight) return;
    setState(() => _saving = true);
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths(selected);
      if (!context.mounted) return;
      if (paths.isEmpty) throw StateError('所选文件不存在');

      final box = context.findRenderObject() as RenderBox?;
      final origin = box == null
          ? null
          : box.localToGlobal(Offset.zero) & box.size;
      final result = await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: '保存或分享录音',
          subject: '录音导出',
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
        SnackBar(
          content: Text(
            '无法分享：${error.failed.length} 个文件无法导出，请检查文件后重试',
          ),
        ),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('无法打开分享菜单，请重试')));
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
    final hiddenSuffix = hiddenCount > 0
        ? '\n其中 $hiddenCount 项不在当前搜索结果中，已一并选中。'
        : '';
    const copies = '同一录音的 .wav/.opus/.ogg/.opus.bin 副本会一并删除。';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: Text(single ? '删除这个本地录音？' : '删除所选录音？'),
        content: Text(
          single
              ? '将永久删除这个本地录音，以及对应的文字稿/说话人姓名/翻译；'
                    '$copies此操作无法撤销。'
              : '将永久删除所选的 $count 个本地录音，以及对应的文字稿/说话人姓名/翻译；'
                    '$copies此操作无法撤销。'
                    '$hiddenSuffix',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除', style: TextStyle(color: AppColors.coral)),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _deleteSelected(
    BuildContext context, {
    required Set<String> selected,
    required int hiddenCount,
  }) async {
    if (selected.isEmpty || _mutationInFlight) return;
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
    if (_mutationInFlight) return;
    final confirmed = await _confirmLocalDelete(
      context,
      count: 1,
      hiddenCount: 0,
      single: true,
    );
    if (!confirmed || !context.mounted) return;

    final controller = context.read<RecorderController>();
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
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(content: Text(failed ? '删除失败，请重试' : '已删除 1 个录音')),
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
    setState(() => _saving = true);
    try {
      final paths = await context
          .read<RecorderController>()
          .prepareLocalSharePaths([path]);
      if (paths.isEmpty) throw StateError('录音文件不存在');
      if (!context.mounted) return;
      await SharePlus.instance.share(
        ShareParams(
          files: paths.map(XFile.new).toList(),
          title: '保存或分享录音',
          subject: '录音导出',
          sharePositionOrigin: origin,
        ),
      );
    } on LocalSharePreparationException catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '无法分享：${error.failed.length} 个文件无法导出，请检查文件后重试',
          ),
        ),
      );
    } catch (error) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('无法打开分享菜单，请重试')));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  /// Single-row rename from the row context menu.
  Future<void> _renameOne(BuildContext context, String path) async {
    if (_mutationInFlight) return;
    final controller = context.read<RecorderController>();
    if (_renameBusy(controller)) return;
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
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(reason.isEmpty ? '无法重命名，请检查名称后重试' : reason)),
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

  /// Executes the already-confirmed batch delete.
  ///
  /// P0-3: a partial failure keeps exactly the still-present paths selected and
  /// stays in selection mode, so the SnackBar's 「重试」 repeats only those.
  ///
  /// [paths] is the failure snapshot handed to 「重试」. It is intersected with
  /// the current selection, so rows the user checked after the SnackBar
  /// appeared are never deleted without their own confirmation, while rows the
  /// user unchecked are skipped. When omitted, the current selection is used.
  Future<void> _runDeleteSelected(
    BuildContext context, {
    Set<String>? selection,
    Iterable<String>? paths,
  }) async {
    if (_mutationInFlight) return;
    final source = selection ?? _selected;
    final confirmed = paths?.toSet();
    final requested = (confirmed == null
        ? source.toList(growable: false)
        : _selected.where(confirmed.contains).toList(growable: false));
    if (requested.isEmpty) return;
    final controller = context.read<RecorderController>();
    // Selections added after the confirmed call are not part of it; keep them
    // selected once the failures are folded back in.
    final requestedSet = requested.toSet();
    final untouched = _selected.where((p) => !requestedSet.contains(p)).toSet();
    setState(() => _deleting = true);
    ({int deleted, List<String> failed}) result;
    try {
      result = await controller.deleteLocalExports(requested);
    } finally {
      // A throwing controller must not leave the local list locked forever.
      if (mounted) setState(() => _deleting = false);
    }
    if (!context.mounted) return;

    // Failures are identified from the catalog, not the display strings: a
    // path that is still exported after the call was not deleted.
    final stillExported = controller.exportedPaths.toSet();
    final failedPaths = requested.where(stillExported.contains).toSet();
    final remaining = <String>{...untouched, ...failedPaths};
    setState(() {
      _selected
        ..clear()
        ..addAll(remaining);
      _selecting = remaining.isNotEmpty;
    });

    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          failedPaths.isEmpty
              ? '已删除 ${result.deleted} 个录音'
              : '已删除 ${result.deleted} 个录音，${failedPaths.length} 个失败',
        ),
        action: failedPaths.isEmpty
            ? null
            : SnackBarAction(
                label: '重试',
                onPressed: () {
                  if (!mounted) return;
                  _runDeleteSelected(context, paths: failedPaths);
                },
              ),
      ),
    );
  }

  /// Opens the batch rename dialog for the current local selection.
  ///
  /// Only the local tab calls this. Locked/exporting rows never open the
  /// dialog; the controller still runs its own guard for every item.
  Future<void> _renameSelected(BuildContext context) async {
    if (_mutationInFlight) return;
    final controller = context.read<RecorderController>();
    if (_renameBusy(controller)) return;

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
    final text = outcome.failed.isEmpty
        ? outcome.renamed > 0
              ? '已重命名 ${outcome.renamed} 个录音'
              : '没有需要重命名的录音'
        : outcome.renamed > 0
        ? '已重命名 ${outcome.renamed} 个录音，${outcome.failed.length} 个失败'
        : '${outcome.failed.length} 个重命名失败';
    messenger.showSnackBar(SnackBar(content: Text(text)));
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
      if (_selecting && !_saving && !_deleting) _toggleSelecting();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete ||
        key == LogicalKeyboardKey.backspace) {
      if (_selecting && !_saving && !_deleting && !_renaming) {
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
      if (!_saving && !_deleting) {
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
    final renameDisabled =
        _saving ||
        _deleting ||
        _renaming ||
        _renameBusy(c) ||
        effectiveSelected.isEmpty ||
        hasLockedSelection;
    // The row context menu mirrors the batch toolbar: any export/download/
    // auto-transfer window closes the mutating entries before the controller
    // guard would reject them after confirmation.
    final rowMenuBusy = _mutationInFlight || _renameBusy(c);
    // §8.5: selections hidden by the current query stay selected; surface how
    // many of them the batch actions will still include.
    final visiblePaths = selecting && widget.query.isNotEmpty
        ? filtered.toSet()
        : const <String>{};
    final hiddenSelectedCount = selecting && widget.query.isNotEmpty
        ? effectiveSelected.where((path) => !visiblePaths.contains(path)).length
        : 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _RecordingSearchBar(
          fieldKey: const ValueKey('local-recording-search'),
          boxKey: const ValueKey('local-recording-search-box'),
          sortKey: const ValueKey('local-recording-sort'),
          selectKey: const ValueKey('local-select-toggle'),
          hint: '搜索标题或文字稿',
          controller: widget.searchController,
          focusNode: widget.searchFocusNode,
          sort: widget.sort,
          selecting: _selecting,
          onToggleSelecting: _saving || _deleting ? null : _toggleSelecting,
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
            saveLabel: _saving ? '保存中…' : '保存所选',
            showRename: true,
            onRename: renameDisabled ? null : () => _renameSelected(context),
            onSelectAll: _saving || _deleting || selectablePaths.isEmpty
                ? null
                : () => setState(() {
                    _selected
                      ..clear()
                      ..addAll(selectablePaths);
                  }),
            onClear: _saving || _deleting || _selected.isEmpty
                ? null
                : () => setState(_selected.clear),
            onCancel: _saving || _deleting ? null : _toggleSelecting,
            onSave:
                effectiveSelected.isEmpty || _saving || _deleting || _renaming
                ? null
                : () => _saveSelected(context, effectiveSelected),
            onDelete:
                effectiveSelected.isEmpty || _saving || _deleting || _renaming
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
            failureText: '刷新本地列表失败，列表可能不是最新',
            retryingText: '正在重新读取本地库…',
            retryKey: const ValueKey('retry-local-list-stale'),
            retrying: _retryingLocal,
            onRetry: _refreshLocalList,
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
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
                  !c.isLiveSession &&
                  !c.recordingPaused &&
                  !c.isExporting &&
                  !c.needsWifiJoin &&
                  notification.depth == 0 &&
                  notification.metrics.axis == Axis.vertical,
              child: widget.paths.isEmpty && c.localFilesLoading
                ? const _LoadingHint(
                    key: ValueKey('local-list-loading'),
                    label: '正在读取本地录音…',
                  )
                : widget.paths.isEmpty && c.localLibraryLoadFailed
                ? _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.error_outline_rounded,
                      title: '无法读取本地录音',
                      body: '本地目录暂时不可用，请重试。',
                      action: TextButton(
                        key: const ValueKey('retry-local-list'),
                        onPressed: c.refreshLocalFiles,
                        child: const Text('重试'),
                      ),
                    ),
                  )
                : widget.paths.isEmpty
                ? _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.folder_open_rounded,
                      title: '暂无本地录音',
                      body: '用设备开始录音，或在「设备端」下载已有录音。',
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
                            label: const Text('开始录音'),
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, AppLayout.controlMd),
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.md,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              backgroundColor: AppColors.record,
                              foregroundColor: Colors.white,
                              disabledBackgroundColor: AppColors.surfaceAlt,
                              disabledForegroundColor: AppColors.textMuted,
                              textStyle: AppType.button.copyWith(
                                color: Colors.white,
                              ),
                            ),
                          ),
                          TextButton(
                            key: const ValueKey('empty-show-device'),
                            onPressed: widget.onShowDeviceTab,
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, AppLayout.controlMd),
                              padding: const EdgeInsets.symmetric(
                                horizontal: AppSpacing.sm,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              textStyle: AppType.secondary.copyWith(
                                color: AppColors.accent,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            child: const Text('查看设备端'),
                          ),
                        ],
                      ),
                    ),
                  )
                : filtered.isEmpty
                ? _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.search_off_rounded,
                      title: '没有匹配的录音',
                      body: '换个关键词试试，或清除搜索。',
                      action: TextButton(
                        key: const ValueKey('clear-local-search'),
                        onPressed: _clearSearch,
                        child: const Text('清除搜索'),
                      ),
                    ),
                  )
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    key: const PageStorageKey('local-recordings-scroll'),
                    padding: const EdgeInsets.only(bottom: 20),
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) =>
                        const Divider(height: 1, color: AppColors.border),
                    itemBuilder: (context, i) {
                      final path = filtered[i];
                      final transcribingHere =
                          c.localTranscriptionFor(path) != null;
                      return _LocalExportCard(
                        path: path,
                        selecting: _selecting,
                        selected: effectiveSelected.contains(path),
                        current: _isHighlighted(c, path),
                        onSelect: widget.onSelect,
                        onSelectRow: !selectable(path)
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
                            : (origin) => _shareOne(context, path, origin),
                        onDelete: (rowMenuBusy || transcribingHere)
                            ? null
                            : () => _deleteOne(context, path),
                        onRevealInFinder: widget.revealInFinder,
                        onSelected: _saving || _deleting || !selectable(path)
                            ? null
                            : () => setState(() {
                                if (!_selected.add(path)) {
                                  _selected.remove(path);
                                }
                              }),
                        onLongPress: _saving || _deleting || !selectable(path)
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
  }
}

class _SelectionToolbar extends StatelessWidget {
  const _SelectionToolbar({
    required this.count,
    required this.saveLabel,
    required this.allSelected,
    this.onSelectAll,
    this.onClear,
    this.onCancel,
    this.onSave,
    this.onDelete,
    this.onRename,
    this.showRename = false,
    this.saving = false,
    this.deleting = false,
    this.showDownloadMenu = false,
    this.onBleDownload,
    this.bleDownloadDisabledReason,
    this.batchProgress,
    this.batchActive = false,
    this.batchCancelRequested = false,
    this.onCancelBatch,
  });
  final int count;
  final String saveLabel;
  final bool allSelected;
  final VoidCallback? onSelectAll;
  final VoidCallback? onClear;
  final VoidCallback? onCancel;
  final VoidCallback? onSave;
  final VoidCallback? onDelete;
  final VoidCallback? onRename;
  final bool showRename;
  final bool saving;
  final bool deleting;

  /// Device tab only: the 24 px chevron beside「下载所选」.
  final bool showDownloadMenu;

  /// Null makes the BLE menu item disabled; [bleDownloadDisabledReason]
  /// explains why next to the label.
  final VoidCallback? onBleDownload;
  final String? bleDownloadDisabledReason;

  /// Non-null while a serial batch owns the toolbar.
  final BatchProgress? batchProgress;

  /// True from the moment a serial batch owns the link, including the
  /// preparation phase before the first [BatchProgress] is published.
  ///
  /// Only the device tab sets this (from
  /// `RecorderController.bleBatchDownloadActive`); the local list never owns
  /// the BLE link, so its toolbar leaves the default `false`.
  final bool batchActive;

  /// True after the user asked to stop the batch; the current item (or the
  /// preparation step) still runs before the loop exits.
  final bool batchCancelRequested;

  final VoidCallback? onCancelBatch;

  Widget _progress(bool reduceMotion) => SizedBox.square(
    dimension: 20,
    child: reduceMotion
        ? const Icon(
            Icons.hourglass_top_rounded,
            size: 18,
            color: AppColors.accent,
          )
        : const CircularProgressIndicator(strokeWidth: 2),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final reduceMotion = MediaQuery.disableAnimationsOf(context);
      final compact =
          constraints.maxWidth < 340 ||
          MediaQuery.textScalerOf(context).scale(14) > 18;
      // 32 pt text actions keep the macOS control size; the icon actions keep
      // their 48 pt hit target.
      final textButtonStyle = TextButton.styleFrom(
        minimumSize: const Size(44, AppLayout.controlMd),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: AppColors.textSecondary,
        textStyle: AppType.secondary,
      );
      final iconButtonStyle = IconButton.styleFrom(
        minimumSize: const Size.square(AppLayout.selectionBarHeight),
        visualDensity: VisualDensity.standard,
      );
      final progress = batchProgress;
      // `batchActive` covers the preparation window (local catalog reload +
      // per-file stat) before the first item publishes a [BatchProgress];
      // without it the whole window had no visible stop entry.
      final showsBleProgress =
          batchActive ||
          (progress != null && progress.kind == BatchProgressKind.bleDownload);
      Widget toolbarRow() => Container(
        key: const ValueKey('recording-selection-toolbar'),
        // 48 pt matches the icon hit targets; the 1 px bottom border is a
        // foreground decoration so it never changes the bar's height.
        height: AppLayout.selectionBarHeight,
        color: AppColors.surfaceAlt,
        foregroundDecoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: AppColors.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Semantics(
                      label: '已选 $count 项',
                      excludeSemantics: true,
                      child: Text(
                        compact ? '$count 项' : '已选 $count 项',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppType.rowTitle,
                      ),
                    ),
                  ),
                  if (compact)
                    IconButton(
                      tooltip: allSelected ? '清空' : '全选',
                      style: iconButtonStyle,
                      onPressed: allSelected ? onClear : onSelectAll,
                      icon: Icon(
                        allSelected
                            ? Icons.deselect_rounded
                            : Icons.select_all_rounded,
                      ),
                    )
                  else ...[
                    TextButton(
                      style: textButtonStyle,
                      onPressed: onSelectAll,
                      child: const Text('全选'),
                    ),
                    TextButton(
                      style: textButtonStyle,
                      onPressed: onClear,
                      child: const Text('清空'),
                    ),
                  ],
                ],
              ),
            ),
            IconButton(
              tooltip: saveLabel,
              style: iconButtonStyle,
              onPressed: onSave,
              icon: saving
                  ? _progress(reduceMotion)
                  : const Icon(Icons.save_alt_rounded),
            ),
            if (showDownloadMenu)
              SizedBox(
                width: 24,
                height: AppLayout.selectionBarHeight,
                child: PopupMenuButton<String>(
                  key: const ValueKey('device-download-menu'),
                  tooltip: '通过蓝牙逐个下载…',
                  padding: EdgeInsets.zero,
                  onSelected: (value) {
                    if (value == 'ble') onBleDownload?.call();
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem<String>(
                      value: 'ble',
                      enabled: onBleDownload != null,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text('通过蓝牙逐个下载…'),
                          if (bleDownloadDisabledReason != null)
                            Text(
                              bleDownloadDisabledReason!,
                              style: const TextStyle(
                                fontSize: 11,
                                color: AppColors.textMuted,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                  child: const Center(
                    child: Icon(
                      Icons.expand_more_rounded,
                      size: 18,
                      color: AppColors.textSecondary,
                    ),
                  ),
                ),
              ),
            if (showRename)
              IconButton(
                key: const ValueKey('local-rename-selected'),
                tooltip: '重命名',
                style: iconButtonStyle,
                onPressed: onRename,
                icon: const Icon(Icons.edit),
              ),
            IconButton(
              tooltip: deleting ? '删除中…' : '删除所选',
              onPressed: onDelete,
              style: iconButtonStyle,
              color: AppColors.coral,
              icon: deleting
                  ? _progress(reduceMotion)
                  : const Icon(Icons.delete_outline_rounded),
            ),
            IconButton(
              tooltip: '取消选择',
              style: iconButtonStyle,
              onPressed: onCancel,
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
      );

      Widget batchStrip() {
        // No [BatchProgress] yet: the batch is still reloading the local
        // catalog and stat-ing copies before its first `1A/07`. The controller
        // already owns the link, so keep a stop entry and a label instead of
        // showing nothing. The label stays static because this phase has no
        // measurable progress; an indeterminate bar would animate forever.
        final preparing = progress == null;
        final stopping = batchCancelRequested;
        final title = preparing
            ? (stopping ? '正在停止批量下载…' : '正在准备批量下载…')
            : stopping
            ? '正在停止…（当前项完成后停止）'
            : '正在下载 ${progress.index}/${progress.total}… '
                  '${progress.label}';
        final progressValue = progress == null
            ? null
            : progress.total > 0
            ? progress.index / progress.total
            : null;
        return Padding(
          key: const ValueKey('device-download-progress'),
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Tooltip(
                      message: title,
                      excludeFromSemantics: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: AppColors.textSecondary,
                        ),
                      ),
                    ),
                    if (!preparing) ...[
                      const SizedBox(height: 4),
                      if (!reduceMotion || progressValue != null)
                        ClipRRect(
                          borderRadius: BorderRadius.circular(1),
                          child: LinearProgressIndicator(
                            minHeight: 2,
                            value: progressValue,
                            backgroundColor: AppColors.border,
                            color: AppColors.accent,
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              TextButton(
                key: const ValueKey('device-download-stop'),
                // Stop is between items only: this callback must stay
                // `cancelBleBatchDownload`, never `cancelBleDownload` (the
                // latter aborts the in-flight pull and truncates a `.part`).
                onPressed: preparing
                    ? (stopping ? null : onCancelBatch)
                    : (progress.canCancel && !stopping)
                    ? onCancelBatch
                    : null,
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                ),
                child: const Text('停止'),
              ),
            ],
          ),
        );
      }

      if (!showsBleProgress) return toolbarRow();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [toolbarRow(), batchStrip()],
      );
    },
  );
}

/// §8.5 hidden-selection band: 28 pt minimum, warning fill, 11 pt warning
/// text.
///
/// Selections hidden by the current query stay selected, so this band tells
/// the user that batch actions still include them. The copy wraps instead of
/// truncating when a narrow window or large text needs more than one line.
class _HiddenSelectionHint extends StatelessWidget {
  const _HiddenSelectionHint({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final message = '其中 $count 项不在当前搜索结果中（已一并选中）';
    return Container(
      constraints: const BoxConstraints(minHeight: 28),
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      decoration: const BoxDecoration(
        color: AppColors.warningFill,
        borderRadius: AppRadius.controlBorder,
      ),
      child: Tooltip(
        message: message,
        excludeFromSemantics: true,
        child: Text(
          message,
          style: const TextStyle(
            fontSize: 11,
            height: 1.0,
            color: AppColors.warning,
          ),
        ),
      ),
    );
  }
}

/// Persistent stale-catalog strip above a library list.
///
/// A cached, non-empty list that failed to reload must not look fresh: the
/// strip stays until a reload succeeds (the controller clears its failure flag
/// at the entry of a scan). While a retry runs it reports progress instead of
/// repeating the failure and hiding the button. The local and device tabs use
/// the same strip with their own copy and keys.
class _LibraryStaleStrip extends StatelessWidget {
  const _LibraryStaleStrip({
    required this.stripKey,
    required this.failureText,
    required this.retryingText,
    required this.retryKey,
    required this.retrying,
    required this.onRetry,
    this.retryEnabled = true,
    this.blockedText,
  });

  final Key stripKey;
  final String failureText;
  final String retryingText;
  final Key retryKey;
  final bool retrying;
  final VoidCallback onRetry;

  /// False when the controller would ignore a refresh (export/download/batch/
  /// connecting). The failure stays visible, but a dead-looking enabled button
  /// must not promise a retry that cannot run.
  final bool retryEnabled;

  /// Replaces [failureText] while [retryEnabled] is false, naming what blocks
  /// the retry.
  final String? blockedText;

  @override
  Widget build(BuildContext context) {
    final text = retrying
        ? retryingText
        : retryEnabled
        ? failureText
        : blockedText ?? failureText;
    return Container(
      key: stripKey,
      padding: const EdgeInsets.only(
        left: AppSpacing.sm,
        top: AppSpacing.sm,
        right: AppSpacing.xs,
        bottom: AppSpacing.sm,
      ),
      decoration: const BoxDecoration(
        color: AppColors.warningFill,
        borderRadius: AppRadius.controlBorder,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.meta.copyWith(color: AppColors.warning),
            ),
          ),
          if (!retrying)
            TextButton(
              key: retryKey,
              onPressed: retryEnabled ? onRetry : null,
              style: TextButton.styleFrom(
                // A compact 16 pt box clipped the 14 pt CJK label; the action
                // keeps the height of every other secondary action instead.
                minimumSize: const Size(44, 32),
                padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.standard,
                textStyle: AppType.meta.copyWith(
                  color: AppColors.warning,
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: const Text('重试'),
            ),
        ],
      ),
    );
  }
}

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

  @override
  State<_DeviceFilesTab> createState() => _DeviceFilesTabState();
}

class _DeviceFilesTabState extends State<_DeviceFilesTab> {
  /// True between the start and the end of [refreshDeviceFiles] so the stale
  /// strip can say「正在重新读取设备列表…」without the controller's failure flag
  /// flickering off at the entry of a retry.
  bool _retryingDevice = false;
  final FocusNode _listFocusNode = FocusNode(
    debugLabel: 'device-recordings-list',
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
        const SnackBar(content: Text('正在导出或下载，完成后可刷新设备列表')),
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
    final hiddenSuffix = hiddenCount > 0
        ? '\n其中 $hiddenCount 项不在当前搜索结果中，已一并选中。'
        : '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('删除设备端录音？'),
        content: Text(
          '将删除设备上的 $count 个录音；其中 $missingLocalCount 个尚未保存到本地，删除后无法恢复。本地已保存的 $localCount 个不受影响。'
          '$hiddenSuffix',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除', style: TextStyle(color: AppColors.coral)),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await _runBatchDelete(context, controller);
  }

  /// Runs the already-confirmed batch delete and offers a targeted retry.
  ///
  /// P0-3: the controller only removes confirmed ids from the selection, so a
  /// partial failure leaves the unconfirmed rows selected for this action.
  ///
  /// [fileIds] is the failure snapshot handed to 「重试未确认项」. It is
  /// intersected with the live selection so rows checked after the SnackBar
  /// appeared are never deleted without their own confirmation. A null value
  /// means the first call, which uses the controller's current selection.
  Future<void> _runBatchDelete(
    BuildContext context,
    RecorderController controller, {
    Iterable<int>? fileIds,
  }) async {
    final requested = fileIds
        ?.where(controller.selectedFileIds.contains)
        .toList(growable: false);
    if (requested != null && requested.isEmpty) return;
    final outcome = requested == null
        ? await controller.deleteSelectedDeviceFilesConfirmed()
        : await controller.deleteDeviceFilesConfirmed(requested);
    if (!context.mounted) return;
    final failedIds = List<int>.of(outcome.failed)..sort();
    final unconfirmed = failedIds.length;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          unconfirmed == 0
              ? '已删除 ${outcome.deleted} 个设备端录音'
              : '已删除 ${outcome.deleted} 项，$unconfirmed 项未确认',
        ),
        action: unconfirmed == 0
            ? null
            : SnackBarAction(
                label: '重试未确认项',
                onPressed: () {
                  if (!context.mounted) return;
                  _runBatchDelete(context, controller, fileIds: failedIds);
                },
              ),
      ),
    );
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
        messenger.hideCurrentSnackBar();
        messenger.showSnackBar(const SnackBar(content: Text('所选录音均已有完整本地副本')));
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          scrollable: true,
          title: const Text('通过蓝牙逐个下载'),
          content: Text('将逐个下载所选的 ${ids.length} 个录音；期间请保持设备连接。可随时停止，当前项会先完成。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext, true),
              child: const Text('开始下载'),
            ),
          ],
        ),
      );
      if (confirmed != true || !context.mounted) return;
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
    messenger.hideCurrentSnackBar();
    if (outcome.cancelled) {
      // The user stopped the batch: it is neither a failure nor a list of
      // unfinished work. The remaining rows stay selected (above) so an
      // explicit retry is still possible, but no retry action is offered and
      // no "未完成" count is shown. Items that failed before the stop are
      // still named: the controller clears `errorMessage` for a cancelled
      // batch, so this SnackBar is the only place left to show them.
      final stopped = <String>['已停止批量下载', '已下载 ${outcome.downloaded} 个'];
      if (outcome.failed.isNotEmpty) {
        stopped.add(
          '${outcome.failed.length} 个失败（${outcome.failed.first.reason}）',
        );
      }
      messenger.showSnackBar(SnackBar(content: Text(stopped.join('；'))));
      return;
    }
    final parts = <String>['已下载 ${outcome.downloaded} 个'];
    if (outcome.skipped > 0) {
      parts.add('${outcome.skipped} 个已有本地副本');
    }
    if (pending.isNotEmpty) {
      parts.add('${pending.length} 个未完成');
    }
    messenger.showSnackBar(
      SnackBar(
        content: Text(parts.join('；')),
        action: pending.isEmpty
            ? null
            : SnackBarAction(
                label: '重试未完成',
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
  }) {
    // Covers the whole run, including the preparation before the first item
    // publishes its [BatchProgress].
    if (c.bleBatchDownloadActive) return '正在批量下载';
    if (unknownTake) return '录音状态待确认，请先结束录音';
    if (selectedCount == 0) return '请先选择录音';
    if (selectedLocked || c.fileProcessingBusy) return '录音保存后再下载';
    if (!c.connected) return '请先连接设备';
    if (c.autoTransferActive ||
        c.activeBleDownloadFileId != null ||
        c.deletingDeviceFileIds.isNotEmpty ||
        c.isExporting ||
        c.isWifiExportSession) {
      return '当前传输结束后再下载';
    }
    if (!c.canDownloadOverBle || busy) return '当前传输结束后再下载';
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
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        scrollable: true,
        title: const Text('删除这个设备端录音？'),
        content: Text(
          hasLocal
              ? '本地已保存副本，删除设备上的这个录音不会影响本地文件。此操作无法撤销。'
              : '尚未保存到本地，删除后无法恢复。\n'
                    '将永久删除设备上的这个录音，此操作无法撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除', style: TextStyle(color: AppColors.coral)),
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
          outcome.deleted ? '已删除设备端录音' : '删除未确认，设备端录音仍保留，请稍后重试',
        ),
      ),
    );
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
    final c = context.watch<RecorderController>();
    final refreshSuppressed = _refreshSuppressed(c);
    // One exactness scan per build. The same list answers the download-all
    // button (count + lock reason), the selection save count and each row's
    //「已下载」marker; asking the getter again for each of those would repeat
    // the per-candidate stat. This is a build-local value — never a cache
    // across builds, and never delete/export evidence.
    final unexported = c.unexportedFiles;
    final downloadableCount = unexported.length;
    final anyDownloadLocked = unexported.any(
      (file) =>
          c.recordingView(RecordingReference(fileId: file.fileId)).audioLocked,
    );
    final filtered = FileLibrary.deviceFiles(
      files: c.files,
      query: widget.query,
      sort: widget.sort,
    );
    // Rows read their marker from this map instead of calling the by-id
    // `hasLocalExportCopy` (which re-scans `files` and probes the disk again
    // for every visible row). `unexported` is judged entry by entry, so the
    // membership set is identity-based; first-wins in `files` order matches
    // what `hasLocalExportCopy` answers if a pathological duplicate id
    // appears more than once.
    final unexportedEntries = Set<OfflineFileEntry>.identity()
      ..addAll(unexported);
    final hasLocalByFileId = <int, bool>{};
    for (final file in c.files) {
      hasLocalByFileId.putIfAbsent(
        file.fileId,
        () => !unexportedEntries.contains(file),
      );
    }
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
    // filter of `files`), without a second disk scan.
    final selectedDownloadableCount = selecting
        ? unexported
              .where((file) => c.selectedFileIds.contains(file.fileId))
              .length
        : 0;
    final selectedLocked =
        selecting &&
        c.selectedFileIds.any((id) => !c.canDeleteDeviceFile(id));
    final deleting = c.deletingDeviceFileIds.isNotEmpty;
    // A "may still hold an App take" device cannot safely lose any row: the
    // controller does not know which file belongs to the unresolved take.
    // Batch exports carry the same risk (export also reads/unlocks the take),
    // so both fail closed.
    final unknownTake = c.deviceTakeMayBeOpen;
    // `fileProcessingBusy` closes every batch write (D14). A single row that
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
    );
    // 「通过 Wi-Fi 下载全部」 has no menu row to explain a disabled state, so
    // it carries its own reason. Derived separately from
    // [_bleDownloadBlockedReason]: the button does not need a selection.
    final downloadAllBlockedReason = !c.connected
        ? '请先连接设备'
        : unknownTake
        ? '录音状态待确认，请先结束录音'
        : anyDownloadLocked
        ? '录音保存后再下载'
        : batchExportBlocked
        ? '当前传输结束后再下载'
        : null;

    final headerChildren = <Widget>[
        if (unknownTake) ...[
          InlineBanner(
            key: const ValueKey('device-unknown-take-banner'),
            message: '录音状态待确认：请先结束录音，确认设备状态后再下载或删除设备端录音。',
            color: AppColors.amber,
            icon: Icons.help_outline_rounded,
            maxLines: null,
          ),
          const SizedBox(height: 8),
        ],
        // CP-34: the button is hidden while selecting, but its box stays in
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
                      onPressed: () => startWifiExport(context, c),
                      icon: const Icon(Icons.wifi_rounded),
                      label: const Text('通过 Wi-Fi 下载全部'),
                    )
                  : Tooltip(
                      message: downloadAllBlockedReason,
                      child: OutlinedButton.icon(
                        onPressed: null,
                        icon: const Icon(Icons.wifi_rounded),
                        label: const Text('通过 Wi-Fi 下载全部'),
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
          hint: '搜索录音',
          controller: widget.searchController,
          focusNode: widget.searchFocusNode,
          sort: widget.sort,
          selecting: c.selecting,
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
            saveLabel: selectedDownloadableCount == 0 ? '所选已下载' : '下载所选',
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
                : () => startWifiExport(context, c),
            showDownloadMenu: true,
            onBleDownload: bleDownloadBlockedReason == null
                ? () => _downloadSelectedOverBle(context, c)
                : null,
            bleDownloadDisabledReason: bleDownloadBlockedReason,
            batchProgress: c.batchProgress,
            batchActive: c.bleBatchDownloadActive,
            batchCancelRequested: c.bleBatchDownloadCancelRequested,
            onCancelBatch: c.cancelBleBatchDownload,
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
            '正在处理，可用搜索行的「完成」退出选择',
            key: const ValueKey('device-selection-busy-hint'),
            style: AppType.meta.copyWith(color: AppColors.textSecondary),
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
            failureText: '刷新设备列表失败，列表可能不是最新',
            retryingText: '正在重新读取设备列表…',
            retryKey: const ValueKey('retry-device-list-stale'),
            retrying: _retryingDevice,
            retryEnabled: !refreshSuppressed,
            blockedText: '正在导出或下载，完成后再刷新列表',
            onRetry: _refreshDeviceList,
          ),
        ],
        if (c.selecting || downloadableCount > 0)
          const SizedBox(height: AppSpacing.sm),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final textScaler = MediaQuery.textScalerOf(context);
        final minHeaderViewport = math.max(40.0, textScaler.scale(13) + 28.0);
        final deviceRowReserve =
            AppLayout.deviceRowHeight +
            (textScaler.scale(13) - 13).clamp(0.0, double.infinity) * 2;
        final rowsReserve = deviceRowReserve * 2 + 1;
        final deviceHeaderMaxHeight = constraints.maxHeight.isFinite
            ? math.min(
                constraints.maxHeight,
                math.max(minHeaderViewport, constraints.maxHeight - rowsReserve),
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
                      title: '未连接设备',
                      body: '扫描附近的 soundcore Work（D3200）并连接，即可列出设备端录音。',
                      // Same contract as the device page: a scan is allowed
                      // while already scanning (the sheet restarts the ladder),
                      // but not while a connection is in flight.
                      action: FilledButton.icon(
                        key: const ValueKey('device-empty-scan'),
                        onPressed: c.phase == AppPhase.connecting
                            ? null
                            : () => showScanDevicesSheet(context),
                        icon: const Icon(Icons.radar_rounded, size: 14),
                        label: const Text('扫描设备'),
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
                ? const _LoadingHint(
                    key: ValueKey('device-list-loading'),
                    label: '正在获取录音列表…',
                  )
                : c.files.isEmpty && c.deviceLibraryLoadFailed
                ? _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.error_outline_rounded,
                      title: '无法获取录音列表',
                      body: '请检查设备连接后重试，或下拉刷新。',
                      action: TextButton(
                        key: const ValueKey('retry-device-list'),
                        onPressed: c.refreshDeviceFiles,
                        child: const Text('重试'),
                      ),
                    ),
                  )
                : c.files.isEmpty
                ? _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.inbox_rounded,
                      title: '设备上暂无录音',
                      body: '下拉刷新录音列表。',
                      productImage: 'assets/product/d3200_device_white.webp',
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
                            color: AppColors.accent,
                          ),
                        ),
                        child: const Text('刷新'),
                      ),
                    ),
                  )
                : filtered.isEmpty
                ? _ScrollableHint(
                    hint: _Hint(
                      icon: Icons.search_off_rounded,
                      title: '没有匹配的录音',
                      body: '换个关键词试试，或清除搜索。',
                      action: TextButton(
                        key: const ValueKey('clear-device-search'),
                        onPressed: () {
                          widget.searchController.clear();
                          widget.onQueryChanged('');
                        },
                        child: const Text('清除搜索'),
                      ),
                    ),
                  )
                : ListView.separated(
                    physics: const AlwaysScrollableScrollPhysics(),
                    key: const PageStorageKey('device-recordings-scroll'),
                    padding: const EdgeInsets.only(bottom: 20),
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) =>
                        const Divider(height: 1, color: AppColors.border),
                    itemBuilder: (context, i) {
                      final f = filtered[i];
                      final selected = c.selectedFileIds.contains(f.fileId);
                      // Build-local, first-wins per id; see hasLocalByFileId.
                      final hasLocal = hasLocalByFileId[f.fileId] ?? false;
                      final downloading = c.activeBleDownloadFileId == f.fileId;
                      final deletingFile = c.isDeletingDeviceFile(f.fileId);
                      final locked = c
                          .recordingView(
                            RecordingReference(
                              fileId: f.fileId,
                              path: c.localPathFor(f.fileId),
                            ),
                          )
                          .audioLocked;
                      return _DeviceFileTile(
                        file: f,
                        selecting: c.selecting,
                        selected: selected,
                        current:
                            !c.selecting && widget.highlightFileId == f.fileId,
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
                                  path: c.localPathFor(f.fileId),
                                ),
                              )
                            : () => widget.onSelect!(
                                RecordingReference(
                                  fileId: f.fileId,
                                  path: c.localPathFor(f.fileId),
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
                                hasLocal ||
                                locked
                            ? null
                            : () => c.downloadFileOverBle(f),
                        onCancelDownload: downloading && c.canCancelBleDownload
                            ? c.cancelBleDownload
                            : null,
                        onDelete:
                            widget.busy || !c.canDeleteDeviceFile(f.fileId)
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
    final reference = RecordingReference(
      fileId: controller.fileIdFromPath(path),
      path: path,
    );
    final origin = _rowRect(context);
    final locked = controller.recordingView(reference).audioLocked;
    final encryptedRaw = ExportCatalog.isEncryptedRawPath(path);
    final job = controller.localTranscriptionFor(path);
    final hasTranscript =
        controller.recordingView(reference).text.trim().isNotEmpty;
    final action = await showMenu<_LocalRowAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(globalPosition, globalPosition),
        Offset.zero & overlay.size,
      ),
      items: [
        _rowMenuItem(
          key: ValueKey('local-row-menu-$path-select'),
          value: _LocalRowAction.select,
          label: '选择',
          enabled: !locked && onSelectRow != null,
        ),
        _rowMenuItem(
          key: ValueKey('local-row-menu-$path-play'),
          value: _LocalRowAction.play,
          label: '播放',
          enabled: !locked && !encryptedRaw,
          hint: encryptedRaw ? '加密未解密，不可播放' : null,
        ),
        _rowMenuItem(
          key: ValueKey('local-row-menu-$path-rename'),
          value: _LocalRowAction.rename,
          label: '重命名…',
          enabled: !locked && onRename != null,
        ),
        // A running job swaps the entry for its cancel action; with no job the
        // transcription entry only exists when ASR is configured (owner
        // decision: hidden, not rendered-disabled).
        if (job != null)
          _rowMenuItem(
            key: ValueKey('local-row-menu-$path-cancel-transcribe'),
            value: _LocalRowAction.cancelTranscribe,
            label: '取消转写',
            enabled: !job.cancelling && onCancelTranscribe != null,
          )
        else if (controller.asrConfigured)
          _rowMenuItem(
            key: ValueKey('local-row-menu-$path-transcribe'),
            value: _LocalRowAction.transcribe,
            label: hasTranscript ? '重新转写' : '转写',
            enabled: !locked && !encryptedRaw && onTranscribe != null,
            hint: encryptedRaw ? '加密未解密，无法转写' : null,
          ),
        if (Platform.isMacOS)
          _rowMenuItem(
            key: ValueKey('local-row-menu-$path-reveal'),
            value: _LocalRowAction.reveal,
            label: '在 Finder 中显示',
            enabled: true,
          ),
        _rowMenuItem(
          key: ValueKey('local-row-menu-$path-share'),
          value: _LocalRowAction.share,
          label: '分享…',
          enabled: !locked && onShare != null,
        ),
        _rowMenuItem(
          key: ValueKey('local-row-menu-$path-delete'),
          value: _LocalRowAction.delete,
          label: '删除…',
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
    final reference = RecordingReference(
      fileId: c.fileIdFromPath(path),
      path: path,
    );
    final recording = c.recordingView(reference);
    // recording.text is already normalized by transcriptForPath; normalizing
    // the whole transcript again here only fed a 2-line preview.
    final text = recording.text;
    final loaded = c.playingPath == path;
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
        ) ??
        (recording.audioLocked ? '正在保存' : null);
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
            style: AppType.meta,
          );
    // Multi-select and the「当前详情」marker share one decoration; the marker
    // is suppressed in selection mode so it never reads as a checked row.
    final decorated = selected || (!selecting && current);
    // One row-level label keeps VoiceOver from stitching title, duration,
    // status, date and preview into five unrelated stops. The checkbox and the
    // trailing action stay outside the ExcludeSemantics subtree so they keep
    // their own states.
    final semanticsLabel =
        '${recording.title}，$duration'
        '${status == null ? '' : '，$status'}'
        '${dateText == null ? '' : '，$dateText'}';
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
        const CustomSemanticsAction(label: '操作菜单'): openContextMenuAtCenter,
      },
      child: Container(
        key: ValueKey('recording-row-selection-bar-$path'),
        // Foreground: paint the bar over the full-width row without insetting
        // the InkWell, so the left 3 pt stays clickable and content keeps 12 pt.
        foregroundDecoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: decorated ? AppColors.accent : Colors.transparent,
              width: 3,
            ),
          ),
        ),
        child: Material(
          color: decorated ? AppColors.selected : Colors.transparent,
          child: _RowKeyGuard(
            onKeyEvent: handleRowKey,
            builder: (context, rowFocusNode) => InkWell(
              key: ValueKey('recording-row-$path'),
              focusNode: rowFocusNode,
              splashFactory: NoSplash.splashFactory,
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
                    vertical: AppSpacing.sm,
                  ),
                  child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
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
                                recording.audioLocked || onSelected == null
                                ? null
                                : (_) => onSelected?.call(),
                          ),
                        ),
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.only(
                          top: AppSpacing.xxs,
                          right: AppSpacing.md,
                        ),
                        child: Icon(
                          loaded
                              ? Icons.graphic_eq_rounded
                              : Icons.audio_file_outlined,
                          color: loaded
                              ? AppColors.accent
                              : AppColors.iconMuted,
                          size: 20,
                        ),
                      ),
                    Expanded(
                      child: ExcludeSemantics(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            // The row title stays one line, so a renamed long title
                            // is only readable from the hover tooltip. Manual
                            // trigger mode keeps the platform long-press gesture
                            // free for entering selection mode.
                            Tooltip(
                              message: recording.title,
                              triggerMode: TooltipTriggerMode.manual,
                              excludeFromSemantics: true,
                              child: Text(
                                recording.title,
                                maxLines: titleLines,
                                overflow: TextOverflow.ellipsis,
                                style: AppType.rowTitle,
                              ),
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
                                        valueListenable: c.localTranscription,
                                        builder: (context, _, _) {
                                          final running = c
                                              .localTranscriptionFor(path);
                                          final label = running == null
                                              ? '$duration${status == null ? '' : ' · $status'}'
                                              : running.cancelling
                                              ? '正在取消转写…'
                                              : running.starting
                                              ? '准备转写…'
                                              : '转写中 ${(running.fraction * 100).round().clamp(0, 100)}%';
                                          return Text(
                                            label,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: AppType.meta.copyWith(
                                              color: AppColors.textSecondary,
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
                                  // with the row end. At 2.0× its intrinsic width
                                  // can exceed the row: share the space instead of
                                  // overflowing.
                                  if (MediaQuery.textScalerOf(context)
                                          .scale(1) >=
                                      2.0)
                                    Expanded(child: dateColumn)
                                  else
                                    dateColumn,
                                ],
                              ],
                            ),
                            if (text.isNotEmpty && !selecting) ...[
                              const SizedBox(height: AppSpacing.xs),
                              Text(
                                text,
                                key: ValueKey('recording-preview-$path'),
                                // 72 pt rows keep one preview line: title 18 +
                                // meta 14 + preview 17 + 16 pt padding = 65, so
                                // the row stays scannable without hiding it.
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppType.body.copyWith(
                                  color: AppColors.textSecondary,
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
                      const Padding(
                        padding: EdgeInsets.only(
                          top: AppSpacing.xxs,
                          left: AppSpacing.sm,
                        ),
                        child: Tooltip(
                          message: '录音保存后可选择',
                          child: Icon(
                            Icons.lock_outline_rounded,
                            color: AppColors.iconMuted,
                            size: 12,
                          ),
                        ),
                      ),
                    if (!selecting)
                      const Padding(
                        padding: EdgeInsets.only(
                          top: AppSpacing.xxs,
                          left: AppSpacing.sm,
                        ),
                        child: Icon(
                          Icons.chevron_right_rounded,
                          color: AppColors.iconMuted,
                          size: 16,
                        ),
                      ),
                    if (selecting) const SizedBox(width: AppSpacing.sm),
                  ],
                ),
              ),
            ),
          ),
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

enum _DeviceRowAction { select, download, delete, rename }

/// Shared row context-menu item.
///
/// Disabled entries stay visible so the menu does not change height between
/// states; the optional [hint] is used for the device rename explanation.
PopupMenuItem<T> _rowMenuItem<T>({
  required Key key,
  required T value,
  required String label,
  required bool enabled,
  String? hint,
}) {
  final color = enabled ? AppColors.textPrimary : AppColors.textMuted;
  return PopupMenuItem<T>(
    key: key,
    value: value,
    enabled: enabled,
    height: hint == null ? kMinInteractiveDimension : 60,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: AppType.rowTitle.copyWith(color: color)),
        if (hint != null) ...[
          const SizedBox(height: AppSpacing.xxs),
          Text(
            hint,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: AppType.meta.copyWith(color: AppColors.textMuted),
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
    final error = ExportCatalog.validateLabel(_input.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    Navigator.pop(context, _input.text.trim());
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('重命名录音'),
    content: TextField(
      key: ValueKey('local-row-rename-input-${widget.path}'),
      controller: _input,
      autofocus: true,
      maxLength: 100,
      decoration: InputDecoration(
        labelText: '录音名称',
        errorText: _error,
        counterText: '',
      ),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _submit, child: const Text('保存')),
    ],
  );
}

/// Kick SoftAP export + join sheet (shared by Home / Files body).
Future<void> startWifiExport(BuildContext context, RecorderController c) async {
  final ep = await c.beginWifiExport();
  if (ep == null || !context.mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: false,
    // No drag handle and no swipe-to-dismiss: the sheet owns the export
    // session, so the only exits are its own buttons.
    enableDrag: false,
    backgroundColor: AppColors.bgElevated,
    constraints: const BoxConstraints(maxWidth: AppLayout.contentMaxWidth),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(
        top: Radius.circular(AppRadius.popover),
      ),
    ),
    builder: (ctx) => _WifiJoinSheet(controller: c),
  );
}

/// Full text for the header error card. The card itself is capped at three
/// lines so a long backend message cannot push the library out of view; this
/// dialog keeps the complete message scrollable.
Future<void> _showFilesErrorDetails(BuildContext context, String message) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      scrollable: true,
      title: const Text('错误详情'),
      content: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(dialogContext).height * 0.4,
        ),
        child: SingleChildScrollView(
          key: const ValueKey('files-error-details-scroll'),
          child: SelectableText(
            message,
            key: const ValueKey('files-error-details'),
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

class _ExportBanner extends StatelessWidget {
  const _ExportBanner({required this.controller});

  final RecorderController controller;

  @override
  Widget build(BuildContext context) {
    final c = controller;
    final p = c.exportProgress;
    if (p.phase == ExportPhase.idle) return const SizedBox.shrink();

    Color color;
    IconData icon;
    switch (p.phase) {
      case ExportPhase.error:
        color = AppColors.coral;
        icon = Icons.error_outline_rounded;
      case ExportPhase.done:
        color = AppColors.mint;
        icon = Icons.check_circle_outline_rounded;
      case ExportPhase.awaitJoin:
        color = AppColors.amber;
        icon = Icons.wifi_rounded;
      default:
        color = AppColors.accent;
        icon = Icons.cloud_download_rounded;
    }

    // The Wi‑Fi service emits `done` with raw `savedPaths` before the
    // controller has converted and byte-verified them. Never render that raw
    // list as saved: until verification finishes show a neutral checking line,
    // afterwards trust only `wifiExportSavedPaths`.
    final verifying = p.phase == ExportPhase.done && !c.wifiExportVerified;
    final savedPaths = c.wifiExportVerified
        ? c.wifiExportSavedPaths
        : const <String>[];
    final savedNames = savedPaths
        .take(3)
        .map((e) => e.split('/').last)
        .join(', ');
    final savedText =
        '已保存到应用 Documents/AnkerRecorder/exports\n'
        '$savedNames${savedPaths.length > 3 ? ' 等 ${savedPaths.length} 个' : ''}';
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final progressValue = p.phase == ExportPhase.transferring
        ? p.batchFraction
        : null;

    return SurfaceCard(
      key: const ValueKey('files-export-banner'),
      borderColor: color.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 20),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  verifying
                      ? '正在校验文件完整性…'
                      // An all-rejected transfer sets phase=error while the
                      // controller's message still says 「导出完成但没有完整
                      // 文件」. Never echo a completion word for a failed
                      // transfer; the error line below carries the detail.
                      : p.phase == ExportPhase.error
                      ? '导出未完成'
                      : p.message.isNotEmpty
                      ? p.message
                      : p.phase.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
              if (p.phase == ExportPhase.done || p.phase == ExportPhase.error)
                IconButton(
                  tooltip: '关闭',
                  onPressed: c.clearExportState,
                  icon: const Icon(Icons.close, size: 18),
                  color: AppColors.textMuted,
                )
              else if (p.phase != ExportPhase.idle)
                TextButton(
                  onPressed: c.cancelWifiExport,
                  child: const Text('取消'),
                ),
            ],
          ),
          if (p.phase == ExportPhase.transferring ||
              p.phase == ExportPhase.connectingWs) ...[
            const SizedBox(height: 10),
            if (!reduceMotion || progressValue != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: progressValue,
                  minHeight: 6,
                  backgroundColor: AppColors.border,
                  color: color,
                ),
              ),
            const SizedBox(height: 6),
            Text(
              p.totalFiles > 0
                  ? '文件 ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.phase == ExportPhase.transferring && p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                        '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}'
                  : '',
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 11,
              ),
            ),
          ],
          if (savedPaths.isNotEmpty) ...[
            const SizedBox(height: 8),
            Tooltip(
              message: savedText,
              excludeFromSemantics: true,
              child: Text(
                savedText,
                key: const ValueKey('files-export-saved-paths'),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 11,
                ),
              ),
            ),
          ],
          if (p.error != null) ...[
            const SizedBox(height: 6),
            Tooltip(
              message: p.error!,
              excludeFromSemantics: true,
              child: Text(
                p.error!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: AppColors.coral, fontSize: 12),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

const _pendingBannerKey = ValueKey('files-pending-export-banner');
const _pendingContinueKey = ValueKey('files-pending-export-continue');
const _pendingDiscardKey = ValueKey('files-pending-export-discard');
const _pendingCancelKey = ValueKey('files-pending-export-cancel');
const _pendingBlockedKey = ValueKey('files-pending-export-blocked');
const _pendingErrorKey = ValueKey('files-pending-export-error');
const _pendingVerifyingKey = ValueKey('files-pending-export-verifying');
const _pendingStatusKey = ValueKey('files-pending-export-status');

const _pendingContinueFailedMessage = '未能开始继续导出：请确认设备已连接，且当前没有录音或传输。';
const _pendingManualContinueFailedMessage = '未能开始继续导出：请确认已加入设备热点后重试。';
const _pendingDiscardFailedMessage = '未能丢弃续传计划，请稍后重试。';

const _pendingAutoStartingMessage = '设备热点启动中…';
const _pendingAutoJoiningPrefix = '正在自动连接设备热点';
const _pendingAutoConnectedPrefix = '已连接设备热点';

bool _isAutoJoinProgress(ExportProgress p) =>
    p.phase == ExportPhase.awaitJoin &&
    (p.message == _pendingAutoStartingMessage ||
        p.message.startsWith(_pendingAutoJoiningPrefix) ||
        p.message.startsWith(_pendingAutoConnectedPrefix));

String? _continueBlockedReason(RecorderController c, ExportProgress p) {
  if (p.phase == ExportPhase.done && !c.wifiExportVerified) {
    return '正在校验文件完整性…';
  }
  if (!c.connected) return '请先连接设备后再继续导出';
  if (c.deviceTakeMayBeOpen) return '录音状态待确认，请先结束录音';
  if (c.recording ||
      c.recordingPaused ||
      c.realtimeState.active ||
      c.fileProcessingBusy) {
    return '录音保存完成后再继续导出';
  }
  if (c.bleBatchDownloadActive ||
      c.downloadingFileId != null ||
      c.autoTransferActive) {
    return '当前传输结束后再继续导出';
  }
  if (c.isWifiExportSession || c.isExporting) return '当前导出结束后再继续';
  if (c.phase == AppPhase.busy) return '设备忙碌中，请稍后再继续导出';
  return null;
}

/// Keyed message slot so finders and accessibility can target the wrapper
/// while the visible line stays a plain [Text].
Widget _pendingMessage(Key key, String text, {TextStyle? style}) {
  return Column(
    key: key,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [Text(text, style: style)],
  );
}

/// Resume entry for a previously interrupted batch export.
///
/// The banner stays local to the library header: it reads the controller's
/// pending flag and progress through the parent rebuild and never adds its
/// own timers, streams or listeners. Every visible state keeps at least one
/// working exit (continue / discard / cancel).
class _PendingExportBanner extends StatefulWidget {
  const _PendingExportBanner({required this.controller});

  final RecorderController controller;

  @override
  State<_PendingExportBanner> createState() => _PendingExportBannerState();
}

class _PendingExportBannerState extends State<_PendingExportBanner> {
  Future<void>? _pendingContinueFuture;
  Future<void>? _manualContinueFuture;
  bool _continueWasAccepted = false;
  ExportProgress? _continueBaselineProgress;
  AppPhase? _continueBaselinePhase;
  bool _discarding = false;
  bool _cancelling = false;
  String? _actionError;

  @override
  void didUpdateWidget(covariant _PendingExportBanner oldWidget) {
    super.didUpdateWidget(oldWidget);
    final c = widget.controller;
    if (_pendingContinueFuture == null) {
      // An accepted pending continue may only keep the stale manual-wait
      // fallback while its own auto-join progress still stands. Any other
      // progress (for example a brand-new export starting with openingSoftAp
      // and entering the same auto hotspot wait) owns a fresh run and must
      // not inherit that acceptance.
      if (!_isAutoJoinProgress(c.exportProgress)) {
        _continueWasAccepted = false;
      }
    } else if (!_continueWasAccepted) {
      if (!identical(c.exportProgress, _continueBaselineProgress) ||
          c.phase != _continueBaselinePhase) {
        _continueWasAccepted = true;
      }
    }
  }

  void _startContinue() {
    final c = widget.controller;
    if (_pendingContinueFuture != null || _discarding || _cancelling) return;
    setState(() => _actionError = null);
    final baselineProgress = c.exportProgress;
    final baselinePhase = c.phase;
    _continueBaselineProgress = baselineProgress;
    _continueBaselinePhase = baselinePhase;
    _continueWasAccepted = false;
    var failed = false;
    Future<void> raw;
    try {
      raw = c.continuePendingWifiExport();
    } catch (_) {
      failed = true;
      raw = Future<void>.value();
    }
    final completion = raw.then<void>(
      (_) {},
      onError: (Object _) {
        failed = true;
      },
    );
    late final Future<void> tracked;
    tracked = completion.whenComplete(() {
      if (!identical(_pendingContinueFuture, tracked)) return;
      final finalChanged =
          !identical(c.exportProgress, baselineProgress) ||
          c.phase != baselinePhase;
      final accepted = _continueWasAccepted || finalChanged;
      if (!mounted) return;
      setState(() {
        _pendingContinueFuture = null;
        if (finalChanged) _continueWasAccepted = true;
        if (failed ||
            (!accepted &&
                c.hasPendingWifiExport &&
                !c.isWifiExportSession &&
                !c.isExporting)) {
          _actionError = _pendingContinueFailedMessage;
        }
      });
    });
    setState(() {
      _pendingContinueFuture = tracked;
    });
  }

  void _startManualContinue() {
    final c = widget.controller;
    if (_manualContinueFuture != null || _discarding || _cancelling) return;
    setState(() => _actionError = null);
    final baselineProgress = c.exportProgress;
    final baselinePhase = c.phase;
    var failed = false;
    Future<void> raw;
    try {
      raw = c.continueWifiExport().then<void>((_) {});
    } catch (_) {
      failed = true;
      raw = Future<void>.value();
    }
    final completion = raw.then<void>(
      (_) {},
      onError: (Object _) {
        failed = true;
      },
    );
    late final Future<void> tracked;
    tracked = completion.whenComplete(() {
      if (!identical(_manualContinueFuture, tracked)) return;
      final finalChanged =
          !identical(c.exportProgress, baselineProgress) ||
          c.phase != baselinePhase;
      if (!mounted) return;
      setState(() {
        _manualContinueFuture = null;
        if (failed || !finalChanged) {
          _actionError = _pendingManualContinueFailedMessage;
        }
      });
    });
    setState(() {
      _manualContinueFuture = tracked;
    });
  }

  Future<void> _cancelBusy() async {
    if (_cancelling || _discarding) return;
    final c = widget.controller;
    setState(() {
      _cancelling = true;
      _actionError = null;
    });
    try {
      await c.cancelWifiExport();
    } catch (e) {
      if (mounted) setState(() => _actionError = '取消导出失败：$e');
    } finally {
      if (mounted) setState(() => _cancelling = false);
    }
  }

  Future<void> _discardPending() async {
    if (_discarding || _cancelling) return;
    final c = widget.controller;
    setState(() {
      _discarding = true;
      _actionError = null;
    });
    final pendingFuture = _pendingContinueFuture;
    final manualFuture = _manualContinueFuture;
    final hadLiveSession = c.isWifiExportSession || c.isExporting;
    final active =
        pendingFuture != null || manualFuture != null || hadLiveSession;
    if (active) {
      try {
        await c.cancelWifiExport();
      } catch (_) {}
    }
    // A pending continue that has not published an export session yet (for
    // example, it is still awaiting the encryption handshake) has nothing
    // live to drain once cancelWifiExport invalidated its run. Waiting for
    // its future here would hold discard behind that handshake timeout and
    // leave the banner without a usable exit.
    final drainPendingContinue =
        pendingFuture != null && (hadLiveSession || manualFuture != null);
    final futuresToDrain = <Future<void>>[
      if (drainPendingContinue) pendingFuture,
      ?manualFuture,
    ];
    for (final future in futuresToDrain) {
      try {
        await future.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    if (drainPendingContinue &&
        identical(_pendingContinueFuture, pendingFuture) &&
        (c.isWifiExportSession || c.isExporting || c.phase == AppPhase.busy)) {
      try {
        await c.cancelWifiExport();
        await pendingFuture.timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
    for (var i = 0; i < 4; i++) {
      if (!c.isWifiExportSession && !c.isExporting) break;
      await Future<void>.microtask(() {});
    }
    Object? lastError;
    Future<bool> attempt() async {
      try {
        await c.discardPendingWifiExport();
      } catch (e) {
        lastError = e;
      }
      return !c.hasPendingWifiExport;
    }

    var cleared = await attempt();
    if (!cleared) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      cleared = await attempt();
    }
    if (!mounted) return;
    setState(() {
      _discarding = false;
      if (!cleared) {
        _actionError = lastError == null
            ? _pendingDiscardFailedMessage
            : '未能丢弃续传计划：$lastError';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final p = c.exportProgress;
    final hasFuture =
        _pendingContinueFuture != null || _manualContinueFuture != null;
    final busyTransfer = c.isExporting;
    final autoJoinActive = _isAutoJoinProgress(p);
    final staleAuto = autoJoinActive && _continueWasAccepted && !hasFuture;
    final autoBusy = autoJoinActive && !staleAuto;
    final manualWait =
        !busyTransfer &&
        !autoBusy &&
        p.phase == ExportPhase.awaitJoin &&
        p.endpoint != null;
    final verifying =
        !busyTransfer &&
        !autoBusy &&
        hasFuture &&
        p.phase == ExportPhase.done &&
        !c.wifiExportVerified;
    final manualBusy =
        !busyTransfer &&
        !autoBusy &&
        !verifying &&
        _manualContinueFuture != null;
    final preparing =
        !busyTransfer &&
        !autoBusy &&
        !manualWait &&
        !verifying &&
        !manualBusy &&
        hasFuture;
    final activeJobs =
        busyTransfer || autoBusy || manualBusy || verifying || preparing;
    final actionsLocked = _discarding || _cancelling;
    final showCancel = activeJobs ? !preparing : hasFuture;
    final blockedReason = hasFuture
        ? '正在继续导出…'
        : _continueBlockedReason(c, p);
    final errorText = _actionError ?? p.error;

    final bool continueEnabled;
    if (activeJobs) {
      continueEnabled = false;
    } else if (manualWait) {
      continueEnabled = _manualContinueFuture == null && !actionsLocked;
    } else {
      continueEnabled = blockedReason == null && !hasFuture && !actionsLocked;
    }
    final continueTooltip = !activeJobs && !manualWait && blockedReason != null
        ? blockedReason
        : null;

    final children = <Widget>[
      Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.sync_problem_rounded, color: AppColors.amber, size: 20),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              '上次导出未完成',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.rowTitle,
            ),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.xxs),
      const Text(
        '继续会重新开启设备热点并传输剩余文件；丢弃不会删除已导出的文件。',
        style: TextStyle(
          color: AppColors.textSecondary,
          fontSize: 12,
          height: 1.4,
        ),
      ),
    ];

    if (actionsLocked) {
      children.add(const SizedBox(height: AppSpacing.xs));
      children.add(
        Text(
          _discarding ? '正在丢弃续传计划…' : '正在取消导出…',
          key: _pendingStatusKey,
          style: const TextStyle(color: AppColors.textSecondary, fontSize: 12),
        ),
      );
    } else if (activeJobs) {
      children.add(const SizedBox(height: AppSpacing.xs));
      if (verifying) {
        children.add(
          _pendingMessage(
            _pendingVerifyingKey,
            '正在校验文件完整性…',
            style: const TextStyle(
              color: AppColors.amber,
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        );
        if (p.message.isNotEmpty && p.message != '正在校验文件完整性…') {
          children.add(const SizedBox(height: AppSpacing.xxs));
          children.add(
            Text(
              p.message,
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
          );
        }
      } else if (preparing) {
        children.add(
          const Text(
            '正在准备继续导出…',
            style: TextStyle(color: AppColors.textSecondary, fontSize: 12),
          ),
        );
      } else {
        children.add(
          Text(
            p.message.isNotEmpty ? p.message : '正在继续导出…',
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
        );
        if (p.phase == ExportPhase.transferring) {
          children.add(const SizedBox(height: AppSpacing.xs));
          children.add(
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: p.batchFraction,
                minHeight: 6,
                backgroundColor: AppColors.border,
                color: AppColors.accent,
              ),
            ),
          );
          if (p.totalFiles > 0) {
            children.add(const SizedBox(height: AppSpacing.xxs));
            children.add(
              Text(
                '文件 ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}',
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 11,
                ),
              ),
            );
          }
        }
        if (errorText != null) {
          children.add(const SizedBox(height: AppSpacing.xs));
          children.add(
            _pendingMessage(
              _pendingErrorKey,
              errorText,
              style: const TextStyle(color: AppColors.coral, fontSize: 12),
            ),
          );
        }
      }
    } else if (manualWait) {
      children.add(const SizedBox(height: AppSpacing.xs));
      if (p.message.isNotEmpty) {
        children.add(
          _pendingMessage(
            _pendingStatusKey,
            p.message,
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontSize: 12,
            ),
          ),
        );
      }
      final ssid = p.ssid;
      final password = p.password;
      if (ssid != null || password != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          Wrap(
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xs,
            children: [
              if (ssid != null)
                Text(
                  'SSID：$ssid',
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              if (password != null)
                Text(
                  '密码：$password',
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
            ],
          ),
        );
      }
      if (errorText != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingErrorKey,
            errorText,
            style: const TextStyle(color: AppColors.coral, fontSize: 12),
          ),
        );
      }
    } else {
      if (errorText != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingErrorKey,
            errorText,
            style: const TextStyle(color: AppColors.coral, fontSize: 12),
          ),
        );
      }
      if (blockedReason != null) {
        children.add(const SizedBox(height: AppSpacing.xs));
        children.add(
          _pendingMessage(
            _pendingBlockedKey,
            blockedReason,
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
        );
      }
    }

    children.add(const SizedBox(height: AppSpacing.sm));
    children.add(
      Wrap(
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.xs,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          AccentButton(
            key: _pendingContinueKey,
            label: '继续',
            height: AppLayout.controlMd,
            expand: false,
            tooltip: continueTooltip,
            onPressed: continueEnabled
                ? (manualWait ? _startManualContinue : _startContinue)
                : null,
          ),
          AccentButton(
            key: _pendingDiscardKey,
            label: '丢弃',
            height: AppLayout.controlMd,
            expand: false,
            filled: false,
            color: AppColors.textMuted,
            onPressed: actionsLocked ? null : _discardPending,
          ),
          if (showCancel)
            AccentButton(
              key: _pendingCancelKey,
              label: '取消',
              height: AppLayout.controlMd,
              expand: false,
              filled: false,
              color: AppColors.textMuted,
              onPressed: actionsLocked ? null : _cancelBusy,
            ),
        ],
      ),
    );

    return SurfaceCard(
      key: _pendingBannerKey,
      borderColor: AppColors.amber.withValues(alpha: 0.45),
      padding: const EdgeInsets.all(AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: children,
      ),
    );
  }
}

class _WifiJoinSheet extends StatefulWidget {
  const _WifiJoinSheet({required this.controller});

  final RecorderController controller;

  @override
  State<_WifiJoinSheet> createState() => _WifiJoinSheetState();
}

class _WifiJoinSheetState extends State<_WifiJoinSheet> {
  bool _running = false;
  bool _reachable = false;
  bool _probing = true;
  bool _autoStarted = false;

  /// True after an attempt finished without a verified, non-empty save set.
  /// The sheet stays open and its primary action becomes 「关闭」 so a failed
  /// all-rejected transfer can never look like the old "导出完成" path.
  bool _attemptFailed = false;
  int _waitGeneration = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _awaitNetwork());
  }

  @override
  void dispose() {
    _waitGeneration++;
    super.dispose();
  }

  Future<void> _awaitNetwork() async {
    final generation = ++_waitGeneration;
    final c = widget.controller;
    bool ok;
    try {
      ok = await c.awaitSoftApNetwork();
    } catch (_) {
      ok = false;
    }
    if (!mounted || generation != _waitGeneration) return;
    setState(() {
      _probing = false;
      _reachable = ok;
    });
    if (ok && !_autoStarted && !_running) {
      await _continueExport();
    }
  }

  Future<void> _continueExport() async {
    if (_running) return;
    // A manual tap after a failed auto-attempt still counts as "started" —
    // it must never race another automatic start underneath it.
    _autoStarted = true;
    setState(() {
      _running = true;
      _attemptFailed = false;
      _probing = false;
    });
    final c = widget.controller;
    try {
      await c.continueWifiExport();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _running = false;
        _attemptFailed = true;
      });
      return;
    }
    if (!mounted) return;
    // Only the controller's verified list counts as success. A raw `done`
    // phase with zero verified paths (every file rejected, or a transfer
    // failure) must keep the sheet open with its error visible.
    final saved = c.wifiExportSavedPaths;
    if (c.wifiExportVerified && saved.isNotEmpty) {
      Navigator.of(context).pop();
      final bleNote = c.connected ? '' : ' 蓝牙已断开，正在自动重连…';
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text('已保存 ${saved.length} 个文件$bleNote'),
            duration: const Duration(seconds: 5),
          ),
        );
      return;
    }
    // Leave _autoStarted set: the automatic start must not retry underneath
    // the error card.
    setState(() {
      _running = false;
      _attemptFailed = true;
    });
    // The inline error card below is easy to miss (esp. on an auto-fired
    // attempt the user didn't watch) — a toast makes the failure obvious.
    final message = c.exportProgress.error ?? c.errorMessage;
    if (message != null && message.isNotEmpty) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(
            content: Text(message),
            backgroundColor: AppColors.coral,
            duration: const Duration(seconds: 4),
          ),
        );
    }
  }

  Future<void> _openWifiSettings() async {
    if (Platform.isMacOS) {
      try {
        // Opens System Settings → Wi‑Fi on modern macOS.
        await Process.run('open', [
          'x-apple.systempreferences:com.apple.wifi-settings-extension',
        ]);
      } catch (_) {
        try {
          await Process.run('open', [
            '/System/Library/PreferencePanes/Network.prefPane',
          ]);
        } catch (_) {}
      }
      return;
    }
    if (Platform.isIOS) {
      // App-Prefs:root=WIFI is a private, undocumented scheme (not usable
      // for App Store review) but works for sideloaded/dev-signed installs
      // like this one and jumps straight to the Wi‑Fi pane. If it's ever
      // blocked by the OS, fall back to this app's own Settings page.
      final opened = await launchUrl(
        Uri.parse('App-Prefs:root=WIFI'),
        mode: LaunchMode.externalApplication,
      ).catchError((_) => false);
      if (opened) return;
      await openAppSettings();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('请返回「设置」首页，点击「无线局域网」加入热点'),
          duration: Duration(seconds: 4),
        ),
      );
    }
  }

  Future<void> _copyJoinHint(String ssid, String password) async {
    await Clipboard.setData(
      ClipboardData(
        text:
            '网络名称：$ssid\n密码：$password\n'
            '（若列表里找不到，用「其他…」手动加入，可能为隐藏网络）',
      ),
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('已复制 SSID 与密码')));
  }

  /// Copies one credential row and confirms which value landed on the
  /// clipboard. The row action used to write silently, leaving the user to
  /// wonder whether the tap registered.
  Future<void> _copyField(String label, String value) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('已复制 $label')));
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final p = c.exportProgress;
    final ssid = p.ssid ?? '—';
    final password = p.password ?? '—';
    final ep = p.endpoint;
    final transferring =
        _running ||
        p.phase == ExportPhase.connectingWs ||
        p.phase == ExportPhase.transferring;
    final verified = c.wifiExportVerified;
    final saved = c.wifiExportSavedPaths;
    final rejected = c.wifiExportRejectedPaths;
    // Only a verified, non-empty save set is success. Everything else that
    // came back from an attempt keeps this sheet open with a close action.
    final failure = _attemptFailed && !transferring;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final transferValue = p.phase == ExportPhase.transferring
        ? p.batchFraction
        : null;

    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // No drag handle: the sheet cannot be dragged or tapped away, so a
            // 40×4 grabber would advertise an interaction that does not exist.
            Text(
              transferring ? '正在导出…' : 'Wi‑Fi 导出',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 12),
            // Step checklist
            _ExportStep(index: 1, title: '设备已应答热点（IP 已就绪）', done: true),
            _ExportStep(
              index: 2,
              title: _probing
                  ? '正在检测热点…'
                  : _reachable
                  ? '已连接到设备 Wi‑Fi'
                  : '手动加入热点（可能隐藏）',
              done: _reachable || transferring,
              active: _probing && !transferring,
            ),
            _ExportStep(
              index: 3,
              title: transferring
                  ? (p.message.isNotEmpty ? p.message : '传输文件中…')
                  : '传输并保存到本机',
              // Green only when the controller verified real saved files. A
              // raw `done` (all rejected / partial) must not look finished.
              done: verified && saved.isNotEmpty,
              active: transferring,
              last: true,
            ),
            const SizedBox(height: 12),
            if (!transferring && p.message.isNotEmpty) ...[
              Column(
                key: const ValueKey('wifi-join-status'),
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    p.message,
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 12,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
            ],
            SurfaceCard(
              borderColor: AppColors.amber.withValues(alpha: 0.45),
              padding: const EdgeInsets.all(12),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(
                    Icons.visibility_off_outlined,
                    color: AppColors.amber,
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'SSID「$ssid」是发给录音豆的热点名（与飞书相同：WiFi-时间戳）。\n'
                      '列表里经常看不到它——多为隐藏网络，请用系统「其他…」手动输入加入，'
                      '不要只在「其他网络」列表里找。\n'
                      '录音豆请保持开机并打开充电盒；热点为 2.4GHz，约需几秒才就绪。',
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            SurfaceCard(
              padding: const EdgeInsets.all(14),
              child: Column(
                children: [
                  _CredRow(
                    label: 'SSID',
                    value: ssid,
                    onCopy: () => _copyField('SSID', ssid),
                  ),
                  const Divider(height: 18, color: AppColors.border),
                  _CredRow(
                    label: '密码',
                    value: password,
                    onCopy: () => _copyField('密码', password),
                  ),
                  if (ep != null) ...[
                    const Divider(height: 18, color: AppColors.border),
                    _CredRow(
                      label: '端点',
                      value: ep.displayEndpoint,
                      onCopy: () => _copyField('端点', ep.displayEndpoint),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 10),
            LayoutBuilder(
              builder: (context, constraints) {
                final stackButtons =
                    constraints.maxWidth < 340 ||
                    MediaQuery.textScalerOf(context).scale(12) > 18;
                final settingsButton = AccentButton(
                  label: '打开 Wi‑Fi 设置',
                  icon: Icons.settings_rounded,
                  filled: false,
                  onPressed: transferring ? null : _openWifiSettings,
                );
                final copyButton = AccentButton(
                  label: '复制凭证',
                  icon: Icons.copy_all_rounded,
                  filled: false,
                  onPressed: transferring
                      ? null
                      : () => _copyJoinHint(ssid, password),
                );
                if (stackButtons) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: AppSpacing.sm,
                    children: [settingsButton, copyButton],
                  );
                }
                return Row(
                  children: [
                    Expanded(child: settingsButton),
                    const SizedBox(width: 10),
                    Expanded(child: copyButton),
                  ],
                );
              },
            ),
            const SizedBox(height: 8),
            const Text(
              '检测到设备热点网络后会自动开始导出；若未检测到，可手动加入热点后点下方按钮继续。'
              '检测仅检查本机网络，不会提前占用设备的 WebSocket 端口。',
              style: TextStyle(color: AppColors.textSecondary, fontSize: 11),
            ),
            // Only shown before the first (automatic) attempt — once that's
            // resolved (success navigates away; failure shows p.error below
            // instead), this must not linger next to an idle "开始导出"
            // button implying a start that already stalled.
            if (_reachable && !transferring && !_autoStarted) ...[
              const SizedBox(height: 8),
              const Row(
                children: [
                  Icon(
                    Icons.check_circle_rounded,
                    color: AppColors.mint,
                    size: 16,
                  ),
                  SizedBox(width: 6),
                  Text(
                    '已检测到设备网络，正在开始导出…',
                    style: TextStyle(color: AppColors.mint, fontSize: 12),
                  ),
                ],
              ),
            ],
            if (transferring) ...[
              const SizedBox(height: 12),
              if (!reduceMotion || transferValue != null)
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: LinearProgressIndicator(
                    value: transferValue,
                    minHeight: 6,
                    backgroundColor: AppColors.border,
                    color: AppColors.mint,
                  ),
                ),
              if (p.totalFiles > 0) ...[
                const SizedBox(height: 6),
                Text(
                  '文件 ${p.currentFileIndex.clamp(0, p.totalFiles) + (p.phase == ExportPhase.transferring && p.currentFileIndex < p.totalFiles ? 1 : 0)} / ${p.totalFiles}'
                  '${p.bytesExpected > 0 ? ' · ${(p.bytesReceived / 1024).toStringAsFixed(1)} / ${(p.bytesExpected / 1024).toStringAsFixed(1)} KB' : ''}',
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              ],
            ],
            if (p.error != null) ...[
              const SizedBox(height: 12),
              InlineBanner(
                key: const ValueKey('wifi-export-error'),
                message: p.error!,
                maxLines: 4,
              ),
            ] else if (failure) ...[
              const SizedBox(height: 12),
              const InlineBanner(
                key: ValueKey('wifi-export-error'),
                message: '导出未完成，没有可用的本地文件。',
                maxLines: 4,
              ),
            ],
            if (rejected.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(
                '未通过完整性校验：${rejected.join('、')}',
                key: const ValueKey('wifi-export-rejected'),
                style: const TextStyle(
                  color: AppColors.coral,
                  fontSize: 12,
                  height: 1.4,
                ),
              ),
            ],
            const SizedBox(height: 16),
            if (failure)
              AccentButton(
                key: const ValueKey('wifi-export-close'),
                label: '关闭',
                icon: Icons.close_rounded,
                color: AppColors.textMuted,
                onPressed: () {
                  // Nothing verified was saved: drop the failed session state
                  // before leaving so the Files banner does not keep showing a
                  // dead transfer.
                  c.clearExportState();
                  Navigator.of(context).pop();
                },
              )
            else ...[
              AccentButton(
                key: const ValueKey('wifi-export-primary'),
                label: transferring
                    ? '导出中…'
                    : _reachable
                    ? '开始导出'
                    : '我已加入 Wi‑Fi — 继续',
                icon: Icons.download_done_rounded,
                color: AppColors.mint,
                onPressed: transferring ? null : _continueExport,
              ),
              const SizedBox(height: 10),
              AccentButton(
                label: '取消导出',
                filled: false,
                color: AppColors.textMuted,
                onPressed: () async {
                  await c.cancelWifiExport();
                  if (context.mounted) Navigator.of(context).pop();
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ExportStep extends StatelessWidget {
  const _ExportStep({
    required this.index,
    required this.title,
    required this.done,
    this.active = false,
    this.last = false,
  });

  final int index;
  final String title;
  final bool done;
  final bool active;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    final badgeSize = math.max(
      22.0,
      MediaQuery.textScalerOf(context).scale(11) + 10.0,
    );
    final color = done
        ? AppColors.mint
        : active
        ? AppColors.accent
        : AppColors.textMuted;
    return Padding(
      padding: EdgeInsets.only(bottom: last ? 0 : 8),
      child: Row(
        children: [
          Container(
            width: badgeSize,
            height: badgeSize,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: done
                  ? AppColors.mint.withValues(alpha: 0.15)
                  : active
                  ? AppColors.accent.withValues(alpha: 0.12)
                  : AppColors.bgElevated,
              shape: BoxShape.circle,
              border: Border.all(color: color.withValues(alpha: 0.5)),
            ),
            child: done
                ? const Icon(
                    Icons.check_rounded,
                    size: 14,
                    color: AppColors.mint,
                  )
                : Text(
                    '$index',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: color,
                    ),
                  ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              title,
              style: TextStyle(
                fontSize: 13,
                fontWeight: active || done ? FontWeight.w600 : FontWeight.w500,
                color: done || active
                    ? AppColors.textPrimary
                    : AppColors.textMuted,
              ),
            ),
          ),
          if (active && !done)
            SizedBox(
              width: 14,
              height: 14,
              child: reduceMotion
                  ? const Icon(
                      Icons.hourglass_top_rounded,
                      size: 13,
                      color: AppColors.accent,
                    )
                  : const CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: AppColors.accent,
                    ),
            ),
        ],
      ),
    );
  }
}

class _CredRow extends StatelessWidget {
  const _CredRow({
    required this.label,
    required this.value,
    required this.onCopy,
  });

  final String label;
  final String value;
  final VoidCallback onCopy;

  static String _copyTooltip(String label) => switch (label) {
    'SSID' => '复制 SSID',
    '密码' => '复制密码',
    '端点' => '复制端点',
    _ => '复制$label',
  };

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        SizedBox(
          width: 72,
          child: Text(
            label,
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(
              color: AppColors.textPrimary,
              fontWeight: FontWeight.w600,
              fontFeatures: [FontFeature.tabularFigures()],
              fontSize: 13,
            ),
          ),
        ),
        IconButton(
          tooltip: _copyTooltip(label),
          onPressed: onCopy,
          icon: const Icon(Icons.copy_rounded, size: 18),
          color: AppColors.accent,
        ),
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
    this.current = false,
    this.locked = false,
    this.deleting = false,
    this.onTap,
    this.onLongPress,
    this.onSelectRow,
    this.onToggleSelected,
    this.onExport,
    this.onCancelDownload,
    this.onDelete,
  });

  final OfflineFileEntry file;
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

  /// Shown while this row's manual/batch pull can be interrupted. Null for a
  /// background auto transfer, which has no user-facing cancel.
  final VoidCallback? onCancelDownload;
  final VoidCallback? onDelete;

  @override
  State<_DeviceFileTile> createState() => _DeviceFileTileState();
}

class _DeviceFileTileState extends State<_DeviceFileTile> {
  /// Secondary-click menu scoped to this row. It never touches selection.
  Future<void> _showContextMenu(
    BuildContext context,
    Offset globalPosition,
  ) async {
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final renameHint = '设备端名称由录音 ID 生成，暂不支持重命名';
    final action = await showMenu<_DeviceRowAction>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromPoints(globalPosition, globalPosition),
        Offset.zero & overlay.size,
      ),
      items: [
        _rowMenuItem(
          key: ValueKey('device-row-menu-${widget.file.fileId}-select'),
          value: _DeviceRowAction.select,
          label: '选择',
          enabled: widget.onSelectRow != null,
        ),
        _rowMenuItem(
          key: ValueKey('device-row-menu-${widget.file.fileId}'),
          value: _DeviceRowAction.download,
          label: '下载',
          enabled: widget.onExport != null,
        ),
        _rowMenuItem(
          key: ValueKey('device-row-menu-${widget.file.fileId}-delete'),
          value: _DeviceRowAction.delete,
          label: '删除…',
          enabled: widget.onDelete != null,
        ),
        _rowMenuItem(
          key: ValueKey('device-row-menu-${widget.file.fileId}-rename'),
          value: _DeviceRowAction.rename,
          label: '重命名',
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
    final file = widget.file;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    // The actions are always painted: a hover-only reveal left a transparent
    // 48 pt hit target that Tab, VoiceOver and pointer could reach but nobody
    // could see. They were already laid out at every opacity, so showing them
    // costs no row height and never reflows.
    // Multi-select and the「当前详情」marker share one decoration; the marker
    // is suppressed in selection mode so it never reads as a checked row.
    final decorated = widget.selected || (!widget.selecting && widget.current);
    final semanticsLabel =
        '${file.title}，${file.sizeLabel}${widget.hasLocal ? '，已下载' : ''}';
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
        const CustomSemanticsAction(label: '操作菜单'): openContextMenuAtCenter,
      },
      child: Container(
        key: ValueKey('device-recording-row-selection-bar-${file.fileId}'),
        // Foreground: paint the bar over the full-width row without
        // insetting the InkWell, so the left 3 pt stays clickable and
        // content keeps 12 pt.
        foregroundDecoration: BoxDecoration(
          border: Border(
            left: BorderSide(
              color: decorated ? AppColors.accent : Colors.transparent,
              width: 3,
            ),
          ),
        ),
        child: Material(
          color: decorated ? AppColors.selected : Colors.transparent,
          child: _RowKeyGuard(
            onKeyEvent: handleRowKey,
            builder: (context, rowFocusNode) => InkWell(
              key: ValueKey('device-recording-row-${file.fileId}'),
              focusNode: rowFocusNode,
              splashFactory: NoSplash.splashFactory,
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
                      Container(
                        width: 40,
                        height: 40,
                        decoration: const BoxDecoration(
                          borderRadius: AppRadius.panelBorder,
                          color: AppColors.accentSoft,
                        ),
                        child: Icon(
                          widget.hasLocal
                              ? Icons.audiotrack_rounded
                              : Icons.audiotrack_outlined,
                          size: 20,
                          color: AppColors.accent,
                        ),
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
                              Tooltip(
                                message: file.title,
                                triggerMode: TooltipTriggerMode.manual,
                                excludeFromSemantics: true,
                                child: Text(
                                  file.title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.rowTitle,
                                ),
                              ),
                              const SizedBox(height: AppSpacing.xxs),
                              Text(
                                '${file.sizeLabel}'
                                '${widget.hasLocal ? ' · 已下载' : ''}',
                                style: AppType.meta.copyWith(
                                  color: AppColors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      // The lock is outside every `selecting` branch: a row
                      // that cannot be checked must keep saying why while the
                      // checkbox is disabled.
                      if (widget.locked)
                        const Padding(
                          padding: EdgeInsets.only(left: AppSpacing.sm),
                          child: Tooltip(
                            message: '录音保存后可选择',
                            child: Icon(
                              Icons.lock_outline_rounded,
                              color: AppColors.iconMuted,
                              size: 12,
                            ),
                          ),
                        ),
                      if (!widget.selecting)
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (widget.downloading &&
                                widget.onCancelDownload != null)
                              IconButton(
                                key: ValueKey(
                                  'device-cancel-download-${file.fileId}',
                                ),
                                tooltip: '取消下载',
                                onPressed: widget.onCancelDownload,
                                icon: const Icon(
                                  Icons.close_rounded,
                                  color: AppColors.danger,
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
                                    widget.hasLocal && !widget.downloading,
                                child: IconButton(
                                  tooltip: widget.hasLocal
                                      ? '已下载'
                                      : widget.downloading
                                      ? '正在下载'
                                      : '通过蓝牙下载',
                                  onPressed: widget.onExport,
                                  icon: widget.downloading
                                      ? _deviceRowSpinner(
                                          reduceMotion: reduceMotion,
                                          color: AppColors.success,
                                          strokeWidth: 2.5,
                                          staticIcon: Icons.downloading_rounded,
                                        )
                                      : Icon(
                                          widget.hasLocal
                                              ? Icons.download_done_rounded
                                              : Icons.download_rounded,
                                          color:
                                              widget.hasLocal ||
                                                  widget.onExport == null
                                              ? AppColors.iconMuted
                                              : AppColors.success,
                                        ),
                                ),
                              ),
                            IconButton(
                              tooltip: widget.deleting ? '正在删除' : '在设备上删除',
                              onPressed: widget.onDelete,
                              icon: widget.deleting
                                  ? _deviceRowSpinner(
                                      reduceMotion: reduceMotion,
                                      color: AppColors.danger,
                                      strokeWidth: 2,
                                      staticIcon: Icons.hourglass_top_rounded,
                                    )
                                  : Icon(
                                      Icons.delete_outline_rounded,
                                      // A visible but disabled destructive
                                      // control must not keep the danger
                                      // colour; muted marks it unclickable.
                                      color: widget.onDelete == null
                                          ? AppColors.iconMuted
                                          : AppColors.danger,
                                    ),
                            ),
                          ],
                        ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }
}

/// Compact device/local storage strip above the tabs.
///
/// Borderless by design: the library keeps its flat, dense look and the
/// existing "no card" assertions stay valid. Two 11 pt summary lines: the
/// device/local figures, then the auto-delete policy; the WAV action (and the
/// optional pending-delete retry) keeps the content column's right edge below
/// them, so a wrapping policy never leaves the actions at the left edge.
class _StorageOverviewCard extends StatelessWidget {
  const _StorageOverviewCard({
    required this.controller,
    this.onWavCleanupFinished,
    this.compact = false,
  });

  final RecorderController controller;

  /// One-line variant for the 720×560 minimum window.
  final bool compact;

  /// Lets the local tab prune an expanded selection after WAV cleanup.
  final VoidCallback? onWavCleanupFinished;

  Widget _text(String value, {Color color = AppColors.textSecondary}) =>
      Text(value, style: AppType.meta.copyWith(color: color));

  Future<void> _openWavCleanup(BuildContext context) async {
    await showWavCleanupSheet(context, controller);
    onWavCleanupFinished?.call();
  }

  @override
  Widget build(BuildContext context) {
    final StorageSummary summary = controller.storageSummary;
    final retry = summary.pendingDeletes > 0 && controller.connected;
    if (compact) {
      final pending = summary.pendingDeletes > 0
          ? ' · ${summary.pendingLabel}'
          : '';
      return SizedBox(
        key: const ValueKey('storage-overview'),
        height: AppLayout.controlMd,
        child: Row(
          children: [
            Expanded(
              child: Tooltip(
                message: '用完删除设备录音：${summary.autoDeleteEnabled ? "开" : "关"}',
                child: Text(
                  '设备存储 ${summary.deviceLabel} · 本地 ${summary.localLabel}$pending',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.meta.copyWith(color: AppColors.textSecondary),
                ),
              ),
            ),
            if (retry)
              TextButton(
                key: const ValueKey('retry-pending-deletes'),
                onPressed: controller.retryPendingDeviceDeletes,
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, AppLayout.controlMd),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  textStyle: AppType.secondary.copyWith(
                    color: AppColors.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                child: const Text('重试'),
              ),
            TextButton(
              key: const ValueKey('wav-storage-details'),
              onPressed: () => _openWavCleanup(context),
              style: TextButton.styleFrom(
                minimumSize: const Size(44, AppLayout.controlMd),
                padding: EdgeInsets.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: AppType.meta.copyWith(
                  color: AppColors.accent,
                  fontWeight: FontWeight.w600,
                ),
              ),
              child: Text(summary.wavLabel),
            ),
          ],
        ),
      );
    }
    return Column(
      key: const ValueKey('storage-overview'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          spacing: AppSpacing.md,
          runSpacing: AppSpacing.xxs,
          children: [
            _text('设备存储 ${summary.deviceLabel}'),
            _text('本地 ${summary.localLabel}'),
            if (summary.pendingDeletes > 0)
              _text(summary.pendingLabel, color: AppColors.warning),
          ],
        ),
        const SizedBox(height: AppSpacing.xxs),
        // Policy on its own line; the action group keeps the content column's
        // right edge even when it has to wrap below the policy text.
        Text(
          '用完删除设备录音：${summary.autoDeleteEnabled ? "开" : "关"}',
          style: AppType.meta.copyWith(color: AppColors.textSecondary),
        ),
        const SizedBox(height: AppSpacing.xxs),
        // The actions stay one group anchored to the row end; the nested wrap
        // lets the labels grow instead of overflowing at 2× text.
        SizedBox(
          width: double.infinity,
          child: Wrap(
            alignment: WrapAlignment.end,
            spacing: AppSpacing.sm,
            runSpacing: AppSpacing.xxs,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (retry)
                TextButton(
                  key: const ValueKey('retry-pending-deletes'),
                  onPressed: controller.retryPendingDeviceDeletes,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(44, AppLayout.controlMd),
                    padding: EdgeInsets.zero,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                    textStyle: AppType.secondary.copyWith(
                      color: AppColors.accent,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  child: const Text('重试'),
                ),
              // No horizontal padding: the label's right edge is the content
              // column's right edge, and the row anchors every action there.
              TextButton(
                key: const ValueKey('wav-storage-details'),
                onPressed: () => _openWavCleanup(context),
                style: TextButton.styleFrom(
                  minimumSize: const Size(44, AppLayout.controlMd),
                  padding: EdgeInsets.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  visualDensity: VisualDensity.standard,
                  textStyle: AppType.meta.copyWith(
                    color: AppColors.accent,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                child: Text(summary.wavLabel),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

String _sortLabel(RecordingSort sort) {
  switch (sort) {
    case RecordingSort.newest:
      return '最新优先';
    case RecordingSort.oldest:
      return '最早优先';
    case RecordingSort.name:
      return '名称';
    case RecordingSort.duration:
      return '时长';
  }
}

/// Current sort shown next to the sort trigger when there is room.
String _sortStatusLabel(RecordingSort sort) {
  switch (sort) {
    case RecordingSort.newest:
      return '按时间 · 新→旧';
    case RecordingSort.oldest:
      return '按时间 · 旧→新';
    case RecordingSort.name:
      return '按名称';
    case RecordingSort.duration:
      return '按时长';
  }
}

/// Below this width the sort trigger collapses to its 40×40 icon form.
const double _sortLabelMinWidth = 420;

/// Search field + sort menu shared by both library tabs.
class _RecordingSearchBar extends StatefulWidget {
  const _RecordingSearchBar({
    required this.fieldKey,
    required this.boxKey,
    required this.sortKey,
    required this.hint,
    required this.controller,
    required this.sort,
    required this.onQueryChanged,
    required this.onSortChanged,
    required this.onClear,
    this.focusNode,
    this.selecting = false,
    this.onToggleSelecting,
    this.selectKey,
  });

  final Key fieldKey;
  final Key boxKey;
  final Key sortKey;
  final String hint;
  final TextEditingController controller;

  /// Optional owner-provided node (the library keeps one per tab so switching
  /// tabs can drop focus and a click can focus the search). When null the bar
  /// creates and disposes its own.
  final FocusNode? focusNode;
  final RecordingSort sort;
  final ValueChanged<String> onQueryChanged;
  final ValueChanged<RecordingSort> onSortChanged;
  final VoidCallback onClear;

  /// Explicit selection entry (§8.1): idle shows 「选择」, selecting 「完成」.
  /// Hidden when [onToggleSelecting] is null.
  final bool selecting;
  final VoidCallback? onToggleSelecting;
  final Key? selectKey;

  @override
  State<_RecordingSearchBar> createState() => _RecordingSearchBarState();
}

class _RecordingSearchBarState extends State<_RecordingSearchBar> {
  late FocusNode _focusNode;
  late bool _ownsFocusNode;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _attachFocusNode();
  }

  void _attachFocusNode() {
    _ownsFocusNode = widget.focusNode == null;
    _focusNode = widget.focusNode ?? FocusNode(debugLabel: 'library-search');
    _focusNode.addListener(_handleFocusChange);
    _focused = _focusNode.hasFocus;
  }

  void _detachFocusNode() {
    _focusNode.removeListener(_handleFocusChange);
    if (_ownsFocusNode) _focusNode.dispose();
  }

  @override
  void didUpdateWidget(covariant _RecordingSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.focusNode, widget.focusNode)) {
      _detachFocusNode();
      _attachFocusNode();
    }
  }

  void _handleFocusChange() {
    if (!mounted || _focused == _focusNode.hasFocus) return;
    setState(() => _focused = _focusNode.hasFocus);
  }

  @override
  void dispose() {
    _detachFocusNode();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasQuery = widget.controller.text.isNotEmpty;
    final statusLabel = _sortStatusLabel(widget.sort);
    final showSortLabel =
        MediaQuery.textScalerOf(context).scale(13) <= 18;

    Widget fieldBody() => Row(
      children: [
        const SizedBox(width: AppSpacing.sm),
        const Icon(Icons.search_rounded, size: 16, color: AppColors.iconMuted),
        const SizedBox(width: AppSpacing.xs),
        Expanded(
          child: TextField(
            key: widget.fieldKey,
            focusNode: _focusNode,
            controller: widget.controller,
            onChanged: widget.onQueryChanged,
            onSubmitted: widget.onQueryChanged,
            textInputAction: TextInputAction.search,
            textAlignVertical: TextAlignVertical.center,
            style: AppType.body,
            decoration: InputDecoration(
              isDense: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              hintText: widget.hint,
              hintStyle: AppType.body.copyWith(color: AppColors.textMuted),
              contentPadding: const EdgeInsets.symmetric(
                vertical: AppLayout.searchFieldVerticalPadding,
              ),
            ),
          ),
        ),
        if (hasQuery) const SizedBox(width: 28, height: 28),
        const SizedBox(width: AppSpacing.xs),
      ],
    );

    Container fieldShell() => Container(
      key: widget.boxKey,
      constraints: const BoxConstraints(
        minHeight: AppLayout.searchFieldMinHeight,
      ),
      decoration: BoxDecoration(
        color: AppColors.surface,
        borderRadius: AppRadius.controlBorder,
      ),
      // The 2 px focus ring lives in the foreground decoration so switching
      // focus never changes the field's measured 34 pt height.
      foregroundDecoration: BoxDecoration(
        borderRadius: AppRadius.controlBorder,
        border: Border.all(
          color: _focused ? AppColors.focus : AppColors.borderInput,
          width: _focused ? 2 : 1,
        ),
      ),
      child: fieldBody(),
    );

    // §10.4: the visual field keeps a 34 pt minimum height at normal text
    // scales; larger scales grow it instead of clipping. The clear button
    // lives in a 40 pt overlay instead of the field row, so entering a query
    // cannot grow the field.
    final Widget field = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Stack(
        alignment: Alignment.center,
        children: [
          fieldShell(),
          if (hasQuery)
            Positioned(
              right: 0,
              top: 0,
              bottom: 0,
              child: _LibraryClearButton(onPressed: widget.onClear),
            ),
        ],
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final expandSortLabel =
            showSortLabel && constraints.maxWidth >= _sortLabelMinWidth;
        return Row(
          children: [
            Expanded(child: field),
            const SizedBox(width: AppSpacing.sm),
            SizedBox(
              width: expandSortLabel ? null : 40,
              height: 40,
              child: PopupMenuButton<RecordingSort>(
                key: widget.sortKey,
                tooltip: expandSortLabel ? '排序' : '排序：$statusLabel',
                initialValue: widget.sort,
                onSelected: widget.onSortChanged,
                padding: EdgeInsets.zero,
                itemBuilder: (_) => [
                  for (final option in RecordingSort.values)
                    PopupMenuItem(value: option, child: Text(_sortLabel(option))),
                ],
                child: expandSortLabel
                    ? Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.sm,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              Icons.sort_rounded,
                              size: 18,
                              color: AppColors.textSecondary,
                            ),
                            const SizedBox(width: AppSpacing.xs),
                            Text(
                              statusLabel,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.secondary,
                            ),
                          ],
                        ),
                      )
                    : const Center(
                        child: Icon(
                          Icons.sort_rounded,
                          size: 18,
                          color: AppColors.textSecondary,
                        ),
                      ),
              ),
            ),
            if (widget.selectKey != null || widget.onToggleSelecting != null) ...[
              const SizedBox(width: AppSpacing.xs),
              // §8.1 explicit entry: 40 pt hit target, 12 pt secondary label.
              // The text may grow with the text scale; the search field keeps
              // the remaining width and stays usable down to 320 / 2.0×.
              SizedBox(
                height: 40,
                child: TextButton(
                  key: widget.selectKey,
                  onPressed: widget.onToggleSelecting,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 40),
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    textStyle: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  child: Text(
                    widget.selecting ? '完成' : '选择',
                    maxLines: 1,
                    softWrap: false,
                  ),
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

/// Search clear control: 28 pt visual icon with a 40 pt hit target (§10.4).
class _LibraryClearButton extends StatelessWidget {
  const _LibraryClearButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return IconButton(
      tooltip: '清除搜索',
      onPressed: onPressed,
      icon: const Icon(Icons.close_rounded, size: 14),
      color: AppColors.textMuted,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 40, minHeight: 40),
      style: IconButton.styleFrom(
        minimumSize: const Size.square(40),
        maximumSize: const Size.square(40),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        shape: const RoundedRectangleBorder(),
      ),
    );
  }
}

/// Empty lists must still accept the same pull gesture as populated lists.
///
/// The hint is centred while it fits and scrolls instead of overflowing when
/// the window is short or the text scale is large.
class _ScrollableHint extends StatelessWidget {
  const _ScrollableHint({required this.hint});
  final Widget hint;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      physics: const AlwaysScrollableScrollPhysics(),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: constraints.maxHeight.isFinite ? constraints.maxHeight : 0,
        ),
        child: Center(child: hint),
      ),
    ),
  );
}

/// Initial catalog load: a quiet shimmer skeleton instead of a centered
/// spinner. The label stays so the existing copy/key contract is unchanged.
class _LoadingHint extends StatelessWidget {
  const _LoadingHint({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => CustomScrollView(
    physics: const AlwaysScrollableScrollPhysics(),
    slivers: [
      SliverPadding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.lg,
        ),
        sliver: SliverList(
          delegate: SliverChildListDelegate([
            const _SkeletonRow(height: 56),
            const _SkeletonRow(height: 64),
            const _SkeletonRow(height: 56),
            const SizedBox(height: AppSpacing.md),
            Text(label, textAlign: TextAlign.center, style: AppType.secondary),
          ]),
        ),
      ),
    ],
  );
}

class _SkeletonRow extends StatefulWidget {
  const _SkeletonRow({required this.height});

  final double height;

  @override
  State<_SkeletonRow> createState() => _SkeletonRowState();
}

class _SkeletonRowState extends State<_SkeletonRow>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 1200);

  late final AnimationController _shimmer;

  @override
  void initState() {
    super.initState();
    _shimmer = AnimationController(vsync: this, duration: _duration);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // §6.7: 1.2 s shimmer, static when reduce-motion is requested.
    if (MediaQuery.of(context).disableAnimations) {
      _shimmer.stop();
    } else if (!_shimmer.isAnimating) {
      _shimmer.repeat();
    }
  }

  @override
  void dispose() {
    _shimmer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final animated = !MediaQuery.of(context).disableAnimations;
    return AnimatedBuilder(
      key: ValueKey(
        animated ? 'library-skeleton-shimmer' : 'library-skeleton-static',
      ),
      animation: _shimmer,
      builder: (context, _) {
        final shift = _shimmer.value * 4 - 2;
        return Container(
          height: widget.height,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
          child: Row(
            children: [
              _SkeletonBlock(
                width: 32,
                height: 32,
                radius: AppRadius.controlBorder,
                animated: animated,
                shift: shift,
              ),
              const SizedBox(width: AppSpacing.md),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _SkeletonBlock(
                      height: 10,
                      radius: AppRadius.chipBorder,
                      animated: animated,
                      shift: shift,
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    FractionallySizedBox(
                      widthFactor: 0.55,
                      child: _SkeletonBlock(
                        height: 8,
                        radius: AppRadius.chipBorder,
                        animated: animated,
                        shift: shift,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SkeletonBlock extends StatelessWidget {
  const _SkeletonBlock({
    this.width,
    required this.height,
    required this.radius,
    required this.animated,
    required this.shift,
  });

  final double? width;
  final double height;
  final BorderRadius radius;
  final bool animated;
  final double shift;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: animated ? null : AppColors.surfaceAlt,
        borderRadius: radius,
        gradient: animated
            ? LinearGradient(
                begin: Alignment(shift, 0),
                end: Alignment(shift + 1.2, 0),
                colors: const [
                  AppColors.surfaceAlt,
                  AppColors.surface,
                  AppColors.surfaceAlt,
                ],
              )
            : null,
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({
    required this.icon,
    required this.title,
    required this.body,
    this.productImage,
    this.action,
  });

  final IconData icon;
  final String title;
  final String body;
  final String? productImage;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (productImage != null)
                Image.asset(
                  productImage!,
                  height: 64,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) =>
                      Icon(icon, size: 28, color: AppColors.iconMuted),
                )
              else
                Icon(icon, size: 28, color: AppColors.iconMuted),
              const SizedBox(height: AppSpacing.md),
              Text(
                title,
                textAlign: TextAlign.center,
                style: AppType.sectionTitle,
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                body,
                textAlign: TextAlign.center,
                style: AppType.body.copyWith(color: AppColors.textSecondary),
              ),
              if (action != null) ...[
                const SizedBox(height: AppSpacing.sm),
                action!,
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Pull-to-refresh wrapper that omits the animated spinner when the system
/// asks for reduced motion while keeping the same drag-to-refresh callback.
class _RefreshArea extends StatelessWidget {
  const _RefreshArea({
    required this.refreshKey,
    required this.onRefresh,
    required this.notificationPredicate,
    required this.child,
  });

  final Key refreshKey;
  final Future<void> Function() onRefresh;
  final bool Function(ScrollNotification) notificationPredicate;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return RefreshIndicator.noSpinner(
        key: refreshKey,
        onRefresh: onRefresh,
        notificationPredicate: notificationPredicate,
        child: child,
      );
    }
    return RefreshIndicator(
      key: refreshKey,
      onRefresh: onRefresh,
      notificationPredicate: notificationPredicate,
      child: child,
    );
  }
}

/// Gives a list row its own focus node and a keyboard shortcut scope without
/// adding a Tab stop of its own.
class _RowKeyGuard extends StatefulWidget {
  const _RowKeyGuard({required this.onKeyEvent, required this.builder});

  final KeyEventResult Function(FocusNode rowFocusNode, KeyEvent event)
  onKeyEvent;
  final Widget Function(BuildContext context, FocusNode rowFocusNode) builder;

  @override
  State<_RowKeyGuard> createState() => _RowKeyGuardState();
}

class _RowKeyGuardState extends State<_RowKeyGuard> {
  final FocusNode _rowFocusNode = FocusNode(debugLabel: 'recording-row');

  @override
  void dispose() {
    _rowFocusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) => widget.onKeyEvent(_rowFocusNode, event),
      child: widget.builder(context, _rowFocusNode),
    );
  }
}

bool _focusIsInEditable() {
  final focusContext = FocusManager.instance.primaryFocus?.context;
  if (focusContext == null) return false;
  var found = focusContext.widget is EditableText;
  if (found) return true;
  focusContext.visitAncestorElements((element) {
    if (element.widget is EditableText) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

Widget _deviceRowSpinner({
  required bool reduceMotion,
  required Color color,
  required double strokeWidth,
  required IconData staticIcon,
}) {
  if (reduceMotion) {
    return ConstrainedBox(
      constraints: const BoxConstraints.tightFor(width: 20, height: 20),
      child: Center(child: Icon(staticIcon, size: 18, color: color)),
    );
  }
  return SizedBox.square(
    dimension: 20,
    child: CircularProgressIndicator(strokeWidth: strokeWidth, color: color),
  );
}
