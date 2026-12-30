part of '../files_screen.dart';

/// TabBar calls animateTo without arguments. Override both its motion and
/// the duration read by TabBarView, keeping one controller across resizes.
class _LibraryTabController extends TabController {
  _LibraryTabController({required super.vsync}) : super(length: 2);

  bool reduceMotion = false;

  @override
  Duration get animationDuration =>
      reduceMotion ? Duration.zero : AppMotion.standard;

  @override
  void animateTo(
    int value, {
    Duration? duration,
    Curve curve = AppMotion.curve,
  }) {
    super.animateTo(
      value,
      duration: reduceMotion ? Duration.zero : duration ?? animationDuration,
      curve: curve,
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

  static double heightFor(TextScaler scaler) => math.max(
    AppLayout.tabBarHeight,
    scaler.scale(AppType.button.fontSize!) * AppType.button.height! + 12,
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final height = heightFor(MediaQuery.textScalerOf(context));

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

    final colors = context.appColors;
    return SegmentTrack(
      child: SizedBox(
        height: height,
        child: TabBar(
          controller: controller,
          dividerColor: Colors.transparent,
          dividerHeight: 0,
          overlayColor: SegmentTrack.overlay(context),
          splashFactory: NoSplash.splashFactory,
          splashBorderRadius: AppRadius.segmentThumbBorder,
          indicator: SegmentTrack.thumb(context),
          // No bottom stripe: do not reserve its space below the label.
          indicatorWeight: 0,
          indicatorSize: TabBarIndicatorSize.tab,
          indicatorPadding: const EdgeInsets.all(AppSpacing.xxs),
          labelColor: colors.textPrimary,
          unselectedLabelColor: colors.textSecondary,
          labelStyle: AppType.button,
          unselectedLabelStyle: SegmentTrack.unselectedStyle,
          labelPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
          tabs: [
            tab(
              label: localCount > 0
                  ? l.libraryTabLocalCount(localCount)
                  : l.libraryTabLocal,
              indicatorKey: const ValueKey('tab-local-selection-indicator'),
              current: currentIndex == 0,
              selectedCount: localSelectedCount,
            ),
            tab(
              label: deviceCount > 0
                  ? l.libraryTabDeviceCount(deviceCount)
                  : l.libraryTabDevice,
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
      label: context.l10n.librarySelectedCount(count),
      excludeSemantics: true,
      child: Container(
        constraints: const BoxConstraints(
          minWidth: AppLayout.selectionBadgeMinWidth,
        ),
        height: 16,
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
        decoration: BoxDecoration(
          color: context.appColors.accentSoft,
          borderRadius: AppRadius.pillBorder,
        ),
        child: Text(
          '$count',
          maxLines: 1,
          // Keep the badge legible without letting a 2.0× system scale
          // overflow its pill; two-digit counts widen horizontally.
          textScaler: TextScaler.noScaling,
          style: AppType.caption.copyWith(color: context.appColors.accent),
        ),
      ),
    );
  }
}

/// Text scale relative to the nominal 1× size for [fontSize].
///
/// Used to grow compact-layout thresholds with the user's text scale while
/// keeping the 1× boundaries unchanged.
double _textScaleFactor(BuildContext context, double fontSize) =>
    MediaQuery.textScalerOf(context).scale(fontSize) / fontSize;

/// Width of [text] laid out as a single unconstrained line at the ambient
/// text scale, using the same merged style as a rendered `Text`.
double _singleLineTextWidth(
  BuildContext context,
  String text,
  TextStyle style,
) {
  final painter = TextPainter(
    text: TextSpan(
      text: text,
      style: DefaultTextStyle.of(context).style.merge(style),
    ),
    maxLines: 1,
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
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
    this.showTranscribe = false,
    this.onTranscribe,
    this.transcribing = false,
    this.saving = false,
    this.deleting = false,
    this.showDownloadMenu = false,
    this.onBleDownload,
    this.bleDownloadDisabledReason,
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
  final bool showTranscribe;
  final VoidCallback? onTranscribe;
  final bool transcribing;
  final bool saving;
  final bool deleting;

  /// Device tab only: the 24 px chevron beside「下载所选」.
  final bool showDownloadMenu;

  /// Null makes the BLE menu item disabled; [bleDownloadDisabledReason]
  /// explains why next to the label.
  final VoidCallback? onBleDownload;
  final String? bleDownloadDisabledReason;

  Widget _progress(bool reduceMotion, Color accent) => SizedBox.square(
    dimension: 20,
    child: reduceMotion
        ? Icon(Icons.hourglass_top_rounded, size: 18, color: accent)
        : const CircularProgressIndicator(strokeWidth: 2),
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final l = context.l10n;
      final reduceMotion = MediaQuery.disableAnimationsOf(context);
      final textScaler = MediaQuery.textScalerOf(context);
      // Text actions size to their label (12 pt secondary text plus 6 pt
      // padding on each side, floored at the 44 pt minimum); the trailing
      // icon actions keep their fixed 48 pt targets (24 pt for the BLE
      // chevron). The count label is flexible: it ellipsizes with a full
      // tooltip, so only the non-flex controls decide whether the row has to
      // fall back to icons. The width threshold grows with the text scale.
      final selectAllWidth = math.max(
        44.0,
        _singleLineTextWidth(
              context,
              l.librarySelectAll,
              AppType.secondary.copyWith(
                color: context.appColors.textSecondary,
              ),
            ) +
            12,
      );
      final clearWidth = math.max(
        44.0,
        _singleLineTextWidth(
              context,
              l.libraryClearSelection,
              AppType.secondary.copyWith(
                color: context.appColors.textSecondary,
              ),
            ) +
            12,
      );
      final trailingCount = 3 + (showRename ? 1 : 0) + (showTranscribe ? 1 : 0);
      final trailingWidth =
          AppLayout.selectionBarHeight * trailingCount +
          (showDownloadMenu ? 24.0 : 0.0);
      final compact =
          constraints.maxWidth < 340 * _textScaleFactor(context, 14) ||
          textScaler.scale(14) > 18 ||
          selectAllWidth + clearWidth + trailingWidth > constraints.maxWidth;
      final shortCountLabel = l.librarySelectedCountShort(count);
      final countStyle = AppType.rowTitle.copyWith(
        color: context.appColors.textPrimary,
      );
      final shortLabelWidth = _singleLineTextWidth(
        context,
        shortCountLabel,
        countStyle,
      );
      final compactIconCount = trailingCount + 1;
      final downloadMenuWidth = showDownloadMenu ? 24.0 : 0.0;
      final compactIconsWidth48 =
          AppLayout.selectionBarHeight * compactIconCount + downloadMenuWidth;
      final innerWidth = math.max(0.0, constraints.maxWidth - AppSpacing.sm);
      // In very narrow panes (e.g. a 300–320 pt split with 268–288 pt content
      // width), 48 pt icon targets squeeze the selection count into a tiny
      // sliver regardless of whether the transcribe button is shown. Tighten
      // the icon width to 40 pt (or 36 pt for 6-icon ultra-narrow bars) while
      // preserving the 48 pt bar height and full 48 pt targets at wider widths.
      final tightCompact =
          compact &&
          innerWidth < compactIconsWidth48 + shortLabelWidth + AppSpacing.xs;
      final ultraTightIcons =
          tightCompact &&
          compactIconCount >= 6 &&
          innerWidth < 40.0 * compactIconCount + downloadMenuWidth + 28.0;
      final compactIconWidth = ultraTightIcons
          ? 36.0
          : (tightCompact ? 40.0 : AppLayout.selectionBarHeight);
      final effectiveIconsWidth =
          compactIconWidth * compactIconCount + downloadMenuWidth;
      final badgeOnly =
          compact &&
          (innerWidth - effectiveIconsWidth) < shortLabelWidth + AppSpacing.xs;
      // 32 pt text actions keep the macOS control size; the icon actions keep
      // their 48 pt hit target.
      final textButtonStyle = TextButton.styleFrom(
        minimumSize: const Size(44, AppLayout.controlMd),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: context.appColors.textSecondary,
        textStyle: AppType.secondary.copyWith(
          color: context.appColors.textSecondary,
        ),
      );
      final iconButtonStyle = tightCompact
          ? IconButton.styleFrom(
              minimumSize: Size(compactIconWidth, AppLayout.selectionBarHeight),
              maximumSize: Size(compactIconWidth, AppLayout.selectionBarHeight),
              padding: EdgeInsets.zero,
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              visualDensity: VisualDensity.standard,
            )
          : IconButton.styleFrom(
              minimumSize: const Size.square(AppLayout.selectionBarHeight),
              visualDensity: VisualDensity.standard,
            );
      Widget toolbarRow() => Container(
        key: const ValueKey('recording-selection-toolbar'),
        padding: const EdgeInsets.only(left: AppSpacing.sm),
        // 48 pt matches the icon hit targets; the 1 px bottom border is a
        // foreground decoration so it never changes the bar's height. The
        // height is a minimum so scaled text actions can grow the strip
        // instead of clipping.
        constraints: const BoxConstraints(
          minHeight: AppLayout.selectionBarHeight,
        ),
        color: context.appColors.surfaceAlt,
        foregroundDecoration: BoxDecoration(
          border: Border(bottom: BorderSide(color: context.appColors.border)),
        ),
        child: Row(
          children: [
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Tooltip(
                      message: l.librarySelectedCount(count),
                      excludeFromSemantics: true,
                      child: Semantics(
                        label: l.librarySelectedCount(count),
                        excludeSemantics: true,
                        child: badgeOnly
                            ? Container(
                                key: const ValueKey(
                                  'recording-selection-count-badge',
                                ),
                                constraints: const BoxConstraints(
                                  minWidth: AppLayout.selectionBadgeMinWidth,
                                ),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: AppSpacing.xs,
                                  vertical: AppSpacing.xxs,
                                ),
                                decoration: BoxDecoration(
                                  color: context.appColors.accentSoft,
                                  borderRadius: AppRadius.pillBorder,
                                ),
                                child: FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Text(
                                    '$count',
                                    maxLines: 1,
                                    softWrap: false,
                                    textAlign: TextAlign.center,
                                    style: AppType.caption.copyWith(
                                      color: context.appColors.accent,
                                    ),
                                  ),
                                ),
                              )
                            : Text(
                                compact
                                    ? shortCountLabel
                                    : l.librarySelectedCount(count),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: countStyle,
                              ),
                      ),
                    ),
                  ),
                  if (compact)
                    IconButton(
                      tooltip: allSelected
                          ? l.libraryClearSelection
                          : l.librarySelectAll,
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
                      child: Text(l.librarySelectAll),
                    ),
                    TextButton(
                      style: textButtonStyle,
                      onPressed: onClear,
                      child: Text(l.libraryClearSelection),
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
                  ? _progress(reduceMotion, context.appColors.accent)
                  : const Icon(Icons.save_alt_rounded),
            ),
            if (showDownloadMenu)
              SizedBox(
                width: 24,
                height: AppLayout.selectionBarHeight,
                child: PopupMenuButton<String>(
                  key: const ValueKey('device-download-menu'),
                  tooltip: l.libraryBleDownloadOneByOne,
                  padding: EdgeInsets.zero,
                  onSelected: (value) {
                    if (value == 'ble') onBleDownload?.call();
                  },
                  itemBuilder: (context) => [
                    PopupMenuItem<String>(
                      value: 'ble',
                      enabled: onBleDownload != null,
                      // Cap the item width so long English labels and
                      // disabled reasons stay inside the compact panel.
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 260),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Tooltip(
                              message: l.libraryBleDownloadOneByOne,
                              excludeFromSemantics: true,
                              child: Text(
                                l.libraryBleDownloadOneByOne,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (bleDownloadDisabledReason != null)
                              Tooltip(
                                message: bleDownloadDisabledReason!,
                                excludeFromSemantics: true,
                                child: Text(
                                  bleDownloadDisabledReason!,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: AppType.secondary.copyWith(
                                    color: context.appColors.textMuted,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  child: Center(
                    child: Icon(
                      Icons.expand_more_rounded,
                      size: 18,
                      color: context.appColors.textSecondary,
                    ),
                  ),
                ),
              ),
            if (showTranscribe)
              IconButton(
                key: const ValueKey('local-transcribe-selected'),
                tooltip: l.libraryTranscribeSelected,
                style: iconButtonStyle,
                onPressed: onTranscribe,
                icon: transcribing
                    ? _progress(reduceMotion, context.appColors.accent)
                    : const Icon(Icons.subtitles_outlined),
              ),
            if (showRename)
              IconButton(
                key: const ValueKey('local-rename-selected'),
                tooltip: l.libraryRename,
                style: iconButtonStyle,
                onPressed: onRename,
                icon: const Icon(Icons.edit),
              ),
            IconButton(
              tooltip: deleting ? l.libraryDeleting : l.libraryDeleteSelected,
              onPressed: onDelete,
              style: iconButtonStyle,
              color: context.appColors.coral,
              icon: deleting
                  ? _progress(reduceMotion, context.appColors.accent)
                  : const Icon(Icons.delete_outline_rounded),
            ),
            IconButton(
              tooltip: l.libraryCancelSelection,
              style: iconButtonStyle,
              onPressed: onCancel,
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ),
      );

      return toolbarRow();
    },
  );
}

/// §8.5 hidden-selection band: 28 pt minimum with warning fill and text.
///
/// Selections hidden by the current query stay selected, so this band tells
/// the user that batch actions still include them. The copy wraps instead of
/// truncating when a narrow window or large text needs more than one line.
class _HiddenSelectionHint extends StatelessWidget {
  const _HiddenSelectionHint({super.key, required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    final message = context.l10n.libraryHiddenSelectionHint(count);
    return Container(
      constraints: const BoxConstraints(minHeight: 28),
      alignment: Alignment.centerLeft,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
      decoration: BoxDecoration(
        color: context.appColors.warningFill,
        borderRadius: AppRadius.controlBorder,
      ),
      child: Tooltip(
        message: message,
        excludeFromSemantics: true,
        child: Text(
          message,
          style: AppType.secondary.copyWith(color: context.appColors.warning),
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
    final l = context.l10n;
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
      decoration: BoxDecoration(
        color: context.appColors.warningFill,
        borderRadius: AppRadius.controlBorder,
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppType.meta.copyWith(color: context.appColors.warning),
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
                textStyle: AppType.metaAction.copyWith(
                  color: context.appColors.warning,
                ),
              ),
              child: Text(l.libraryRetry),
            ),
        ],
      ),
    );
  }
}

/// Compact device/local storage strip above the tabs.
///
/// Borderless by design: the library keeps its flat, dense look and the
/// existing "no card" assertions stay valid. Two 12 pt summary lines: the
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

  Widget _text(String value, Color color) =>
      Text(value, style: AppType.meta.copyWith(color: color));

  Future<void> _openWavCleanup(BuildContext context) async {
    await showWavCleanupSheet(context, controller);
    onWavCleanupFinished?.call();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final StorageSummary summary = controller.storageSummary;
    final retry = summary.pendingDeletes > 0 && controller.connected;
    final autoDeleteText = summary.autoDeleteEnabled
        ? l.libraryAutoDeleteEnabled
        : l.libraryAutoDeleteDisabled;
    if (compact) {
      final pending = summary.pendingDeletes > 0 ? summary.pendingLabel : null;
      final summaryLine = pending == null
          ? l.libraryStorageSummaryCompact(
              summary.deviceLabelFor(l),
              summary.localLabel,
            )
          : l.libraryStorageSummaryCompactPending(
              summary.deviceLabelFor(l),
              summary.localLabel,
              pending,
            );
      return SizedBox(
        key: const ValueKey('storage-overview'),
        height: AppLayout.controlMd,
        child: LayoutBuilder(
          builder: (context, constraints) {
            // The actions keep their single-line 32 pt row, but a long label
            // (for example English WAV copy at the 320 pt list pane) must
            // ellipsize instead of pushing the row past its edge. Leave the
            // summary a minimum slot; when the labels fit (every existing
            // short one) the measured layout is unchanged.
            final retryReserve = retry
                ? math.min(
                    constraints.maxWidth,
                    math.max(
                      44.0,
                      _singleLineTextWidth(
                            context,
                            l.libraryRetry,
                            AppType.metaAction,
                          ) +
                          1,
                    ),
                  )
                : 0.0;
            final wavMaxWidth = math.max(
              0.0,
              constraints.maxWidth -
                  retryReserve -
                  (retry ? AppSpacing.sm : 0) -
                  48,
            );
            return Row(
              children: [
                Expanded(
                  child: Tooltip(
                    message: autoDeleteText,
                    child: Text(
                      summaryLine,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.meta.copyWith(
                        color: context.appColors.textSecondary,
                      ),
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
                      textStyle: AppType.metaAction.copyWith(
                        color: context.appColors.accent,
                      ),
                    ),
                    child: Text(
                      l.libraryRetry,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                    ),
                  ),
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: wavMaxWidth),
                  child: TextButton(
                    key: const ValueKey('wav-storage-details'),
                    onPressed: () => _openWavCleanup(context),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(44, AppLayout.controlMd),
                      padding: EdgeInsets.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      textStyle: AppType.metaAction.copyWith(
                        color: context.appColors.accent,
                      ),
                    ),
                    child: Tooltip(
                      message: summary.wavLabel,
                      child: Text(
                        summary.wavLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        softWrap: false,
                      ),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      );
    }
    final textScale = _textScaleFactor(context, 13);
    Widget retryButton() => TextButton(
      key: const ValueKey('retry-pending-deletes'),
      onPressed: controller.retryPendingDeviceDeletes,
      style: TextButton.styleFrom(
        minimumSize: const Size(44, AppLayout.controlMd),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        textStyle: AppType.metaAction.copyWith(color: context.appColors.accent),
      ),
      child: Text(l.libraryRetry),
    );

    Widget wavButton() => TextButton(
      key: const ValueKey('wav-storage-details'),
      onPressed: () => _openWavCleanup(context),
      style: TextButton.styleFrom(
        minimumSize: const Size(44, AppLayout.controlMd),
        padding: EdgeInsets.zero,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        textStyle: AppType.metaAction.copyWith(color: context.appColors.accent),
      ),
      child: Text(summary.wavLabel),
    );

    return Column(
      key: const ValueKey('storage-overview'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Wrap(
          alignment: WrapAlignment.spaceBetween,
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xxs,
          children: [
            _text(
              l.libraryStorageDevice(summary.deviceLabelFor(l)),
              context.appColors.textMuted,
            ),
            _text(
              l.libraryStorageLocal(summary.localLabel),
              context.appColors.textMuted,
            ),
          ],
        ),
        if (summary.pendingDeletes > 0)
          _text(summary.pendingLabel, context.appColors.warning),
        LayoutBuilder(
          builder: (context, constraints) {
            // Keep the strip compact (2 lines total) at normal text scales
            // when the policy and trailing actions fit on one row; fall back
            // to stacked wrap at 2× or narrow panes so long policy copy never
            // truncates and the WAV action stays flush with the right edge.
            final policyWidth = _singleLineTextWidth(
              context,
              autoDeleteText,
              AppType.meta.copyWith(color: context.appColors.textMuted),
            );
            final wavWidth = math.max(
              44.0,
              _singleLineTextWidth(
                context,
                summary.wavLabel,
                AppType.metaAction,
              ),
            );
            final retryWidth = retry
                ? math.max(
                        44.0,
                        _singleLineTextWidth(
                          context,
                          l.libraryRetry,
                          AppType.metaAction,
                        ),
                      ) +
                      AppSpacing.sm
                : 0.0;
            final inlineFits =
                textScale <= 1.3 &&
                policyWidth + AppSpacing.sm + retryWidth + wavWidth <=
                    constraints.maxWidth;
            if (inlineFits) {
              return Row(
                children: [
                  Expanded(
                    child: Text(
                      autoDeleteText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppType.meta.copyWith(
                        color: context.appColors.textMuted,
                      ),
                    ),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  if (retry) ...[
                    retryButton(),
                    const SizedBox(width: AppSpacing.sm),
                  ],
                  wavButton(),
                ],
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(height: AppSpacing.xxs),
                Text(
                  autoDeleteText,
                  style: AppType.meta.copyWith(
                    color: context.appColors.textMuted,
                  ),
                ),
                const SizedBox(height: AppSpacing.xxs),
                SizedBox(
                  width: double.infinity,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.xxs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [if (retry) retryButton(), wavButton()],
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }
}

String _sortLabel(RecordingSort sort, AppLocalizations l) {
  switch (sort) {
    case RecordingSort.newest:
      return l.librarySortNewest;
    case RecordingSort.oldest:
      return l.librarySortOldest;
    case RecordingSort.name:
      return l.librarySortName;
    case RecordingSort.duration:
      return l.librarySortDuration;
  }
}

/// Current sort shown next to the sort trigger when there is room.
String _sortStatusLabel(RecordingSort sort, AppLocalizations l) {
  switch (sort) {
    case RecordingSort.newest:
      return l.librarySortStatusNewest;
    case RecordingSort.oldest:
      return l.librarySortStatusOldest;
    case RecordingSort.name:
      return l.librarySortStatusName;
    case RecordingSort.duration:
      return l.librarySortStatusDuration;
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
    this.batchTaskActive = false,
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

  /// Whether a batch task is running on this tab. While selecting, the exit
  /// tooltip then tells the user that leaving selection keeps the task going.
  final bool batchTaskActive;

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
    final l = context.l10n;
    final hasQuery = widget.controller.text.isNotEmpty;
    final statusLabel = _sortStatusLabel(widget.sort, l);
    final showSortLabel = MediaQuery.textScalerOf(context).scale(13) <= 18;

    // Select / done capsule geometry: the pill grows with the label's line
    // height at large text scales, and the hit target follows the pill height
    // (never below 40 pt). The 2 pt focus ring is painted inside the box so
    // focus never moves the layout.
    final capsuleLineHeight =
        MediaQuery.textScalerOf(context).scale(13) * 18 / 13;
    final capsulePillHeight = math.max(28.0, capsuleLineHeight + 8);
    final capsuleHitHeight = math.max(40.0, capsulePillHeight);
    final capsuleColors = context.appColors;
    final capsuleStyle =
        TextButton.styleFrom(
          minimumSize: Size(52, capsuleHitHeight),
          maximumSize: Size(double.infinity, capsuleHitHeight),
          padding: EdgeInsets.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
          alignment: Alignment.center,
          shape: RoundedRectangleBorder(
            borderRadius: AppRadius.selectCapsuleBorder,
          ),
          textStyle: AppType.button,
        ).copyWith(
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              // textSecondary on accentSoft is 4.24:1 in dark mode, so the
              // disabled selecting pill uses textBody instead.
              return widget.selecting
                  ? capsuleColors.textBody
                  : capsuleColors.textSecondary;
            }
            if (states.contains(WidgetState.hovered) ||
                states.contains(WidgetState.pressed)) {
              return capsuleColors.accentHover;
            }
            return capsuleColors.accent;
          }),
          overlayColor: WidgetStateProperty.resolveWith((states) {
            if (widget.selecting) return Colors.transparent;
            if (states.contains(WidgetState.pressed)) {
              return capsuleColors.accentHover.withValues(
                alpha: AppOpacity.pressed,
              );
            }
            if (states.contains(WidgetState.hovered)) {
              return capsuleColors.accentHover.withValues(
                alpha: AppOpacity.hover,
              );
            }
            return Colors.transparent;
          }),
          backgroundBuilder: (context, states, child) {
            final focused = states.contains(WidgetState.focused);
            final hovered = states.contains(WidgetState.hovered);
            final pressed = states.contains(WidgetState.pressed);
            final label = child ?? const SizedBox.shrink();
            if (widget.selecting) {
              final fill = Color.alphaBlend(
                capsuleColors.accentHover.withValues(
                  alpha: pressed
                      ? AppOpacity.pressed
                      : hovered
                      ? AppOpacity.hover
                      : 0,
                ),
                capsuleColors.accentSoft,
              );
              return Center(
                widthFactor: 1,
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minWidth: 52,
                    minHeight: capsulePillHeight,
                  ),
                  child: DecoratedBox(
                    key: const ValueKey('select-capsule-pill'),
                    decoration: BoxDecoration(
                      color: fill,
                      borderRadius: AppRadius.selectCapsuleBorder,
                      border: focused
                          ? Border.all(color: capsuleColors.focus, width: 2)
                          : null,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      child: Center(
                        widthFactor: 1,
                        heightFactor: 1,
                        child: label,
                      ),
                    ),
                  ),
                ),
              );
            }
            return Center(
              widthFactor: 1,
              heightFactor: 1,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 52, minHeight: 28),
                child: DecoratedBox(
                  key: const ValueKey('select-capsule-focus-ring'),
                  decoration: BoxDecoration(
                    borderRadius: AppRadius.selectCapsuleBorder,
                    border: focused
                        ? Border.all(color: capsuleColors.focus, width: 2)
                        : null,
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    child: Center(
                      widthFactor: 1,
                      heightFactor: 1,
                      child: label,
                    ),
                  ),
                ),
              ),
            );
          },
        );

    Widget fieldBody() => Row(
      children: [
        const SizedBox(width: AppSpacing.sm),
        AppIcon(
          AppGlyph.search,
          size: 16,
          color: context.appColors.iconMuted,
        ),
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
            style: AppType.body.copyWith(color: context.appColors.textPrimary),
            decoration: InputDecoration(
              isDense: true,
              filled: false,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              hintText: widget.hint,
              hintStyle: AppType.body.copyWith(
                color: context.appColors.textMuted,
              ),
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
        color: context.appColors.surfaceAlt,
        borderRadius: AppRadius.controlBorder,
      ),
      // The 2 px focus ring lives in the foreground decoration so switching
      // focus never changes the field's measured 34 pt height.
      foregroundDecoration: BoxDecoration(
        borderRadius: AppRadius.controlBorder,
        border: Border.all(
          color: _focused ? context.appColors.focus : context.appColors.border,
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
            ConstrainedBox(
              constraints: BoxConstraints(
                // The expanded label must never be laid out at an unbounded
                // width: cap it so a long status ellipsizes (with its full
                // text tooltip) instead of squeezing the search field.
                maxWidth: expandSortLabel
                    ? math.min(
                        240 * _textScaleFactor(context, 13),
                        constraints.maxWidth * 0.55,
                      )
                    : 40,
              ),
              child: SizedBox(
                width: expandSortLabel ? null : 40,
                height: 40,
                child: PopupMenuButton<RecordingSort>(
                  key: widget.sortKey,
                  tooltip: expandSortLabel
                      ? l.librarySortTooltip
                      : l.librarySortTooltipWithStatus(statusLabel),
                  initialValue: widget.sort,
                  onSelected: widget.onSortChanged,
                  padding: EdgeInsets.zero,
                  itemBuilder: (_) => [
                    for (final option in RecordingSort.values)
                      PopupMenuItem(
                        value: option,
                        child: Text(_sortLabel(option, l)),
                      ),
                  ],
                  child: expandSortLabel
                      ? Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AppSpacing.sm,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              AppIcon(
                                AppGlyph.list,
                                size: 18,
                                color: context.appColors.textSecondary,
                              ),
                              const SizedBox(width: AppSpacing.xs),
                              Flexible(
                                child: Tooltip(
                                  message: statusLabel,
                                  excludeFromSemantics: true,
                                  child: Text(
                                    statusLabel,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: AppType.secondary.copyWith(
                                      color: context.appColors.textSecondary,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        )
                      : Center(
                          child: AppIcon(
                            AppGlyph.list,
                            size: 18,
                            color: context.appColors.textSecondary,
                          ),
                        ),
                ),
              ),
            ),
            if (widget.selectKey != null ||
                widget.onToggleSelecting != null) ...[
              const SizedBox(width: AppSpacing.sm),
              // Select / done capsule: a 28 pt pill (13 / 18 w500 label)
              // inside a 40 pt hit target, Accent text when idle and an
              // accentSoft pill while selecting. The label may grow with the
              // text scale; the search field keeps the remaining width and
              // stays usable down to 320 / 2.0×.
              Tooltip(
                message: widget.selecting
                    ? (widget.batchTaskActive
                          ? l.libraryExitSelectionTaskContinues
                          : l.libraryExitSelection)
                    : l.librarySelect,
                child: TextButton(
                  key: widget.selectKey,
                  onPressed: widget.onToggleSelecting,
                  style: capsuleStyle,
                  child: Text(
                    widget.selecting ? l.libraryDone : l.librarySelect,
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
      tooltip: context.l10n.libraryClearSearch,
      onPressed: onPressed,
      icon: const Icon(Icons.close_rounded, size: 14),
      color: context.appColors.textMuted,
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

/// Hold the scroll extent steady when selection changes.
class _RecordingDivider extends StatelessWidget {
  const _RecordingDivider({required this.hidden});
  final bool hidden;

  @override
  Widget build(BuildContext context) => hidden
      ? const SizedBox(height: 1)
      : Divider(
          height: 1,
          thickness: 1,
          indent: 56,
          endIndent: 8,
          color: context.appColors.border,
        );
}
