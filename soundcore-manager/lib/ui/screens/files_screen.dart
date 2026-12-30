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

import '../../l10n/app_l10n.dart';
import '../../platform/app_log.dart';
import '../../platform/asr_local_transcription.dart';
import '../../protocol/models.dart';
import '../../state/export_catalog.dart';
import '../../state/file_library.dart';
import '../../state/recorder_controller.dart';
import '../../state/wifi_export_outcome.dart';
import '../../state/storage_summary.dart';
import '../../state/transcript_text.dart';
import '../home/auto_delete_notice.dart';
import '../recording_navigation.dart';
import '../recording_presentation.dart';
import '../../theme/app_tokens.dart';
import '../../wifi/wifi_export_service.dart';
import '../widgets/app_icons.dart';
import '../widgets/audio_wave.dart';
import '../widgets/adaptive_segmented.dart';
import '../widgets/batch_rename_dialog.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/transcribe_confirm_dialog.dart';
import '../widgets/wav_cleanup_sheet.dart';
import '../widgets/widgets.dart';
import 'files_screen/batch_task_strip.dart';
import 'files_screen/batch_task_view.dart';

part 'files_screen/local_exports_tab.dart';
part 'files_screen/device_files_tab.dart';
part 'files_screen/file_rows.dart';
part 'files_screen/export_banners.dart';
part 'files_screen/wifi_join_sheet.dart';
part 'files_screen/library_chrome.dart';
part 'files_screen/library_widgets.dart';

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
  late final _LibraryTabController _tabs;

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
    _tabs = _LibraryTabController(vsync: this);
    _tabs.addListener(_handleTabChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tabs.reduceMotion = MediaQuery.disableAnimationsOf(context);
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
          final tabBarReserve = _LibraryTabs.heightFor(textScaler);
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
                      if (c.wifiHotspotNeedsAttention) ...[
                        _HotspotAttentionBanner(controller: c),
                        const SizedBox(height: AppSpacing.sm),
                      ],
                      if (!c.wifiHotspotNeedsAttention &&
                          c.wifiHotspotRecoveryNotice != null) ...[
                        _HotspotRecoveryBanner(controller: c),
                        const SizedBox(height: AppSpacing.sm),
                      ],
                      // The error card goes before the auto-delete disclosure:
                      // the latter can be ~200 pt tall and would push a real
                      // failure below the fold of the header budget.
                      if (error != null) ...[
                        InlineBanner(
                          key: const ValueKey('files-error-banner'),
                          message: error,
                          maxLines: 3,
                          color: context.appColors.danger,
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
                      if (!compactStorage)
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
              SizedBox(
                height: compactStorage ? AppSpacing.xs : AppSpacing.sm,
              ),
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
                        onShowLocalTab: () => _tabs.animateTo(0),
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
