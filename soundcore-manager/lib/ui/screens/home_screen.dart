import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../l10n/app_l10n.dart';
import '../../l10n/app_messages.dart';
import '../../platform/bridge_health.dart';
import '../../state/app_settings_store.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_tokens.dart';
import '../home/workbench_header.dart';
import '../home/workbench_split.dart';
import '../recording_presentation.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/scan_sheet.dart';
import '../widgets/widgets.dart';
import '../widgets/window_drag_area.dart';
import 'files_screen.dart';
import 'recording_detail_screen.dart';

/// A stable recording library; live and saved reading happens in detail routes.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key, this.selectedReference, this.onSelect});

  /// Wide/medium workbench selection. The shell owns it in the real app; a
  /// standalone HomeScreen (tests, previews) falls back to local state.
  final RecordingReference? selectedReference;

  /// Called when a row selects a recording. Null keeps the local selection so
  /// the page still works on its own.
  final ValueChanged<RecordingReference>? onSelect;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _loadedFiles = false;

  /// Used only when [HomeScreen.onSelect] is null (standalone embedding).
  RecordingReference? _localSelectedReference;

  /// Keeps the library body (tab, search, sort, multi-select) alive while the
  /// window crosses the 900 pt breakpoint.
  ///
  /// The wide and narrow layouts mount [FilesBody] in different parents, so a
  /// plain key would recreate its state. A [GlobalKey] lets Flutter move the
  /// same element during the rebuild; the outer `ValueKey('files')` keeps the
  /// library's mount point findable for layout tests and other callers.
  final GlobalKey _filesBodyKey = GlobalKey(debugLabel: 'files-body');

  /// Preferred width of the wide/medium library pane. Layout clamps it to the
  /// available space without changing the stored preference.
  final ValueNotifier<double> _listPaneWidth = ValueNotifier<double>(
    AppLayout.listWidth,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_restoreListPaneWidth());
  }

  @override
  void dispose() {
    _listPaneWidth.dispose();
    super.dispose();
  }

  Future<void> _restoreListPaneWidth() async {
    try {
      final settings = await AppSettingsStore.load();
      if (!mounted) return;
      final stored = settings.listPaneWidth;
      if (stored == null || !stored.isFinite || stored <= 0) return;
      final clamped = stored
          .clamp(AppLayout.listPaneMinWidth, AppLayout.listPaneMaxWidth)
          .toDouble();
      if (clamped != _listPaneWidth.value) {
        _listPaneWidth.value = clamped;
      }
    } catch (_) {
      debugPrint('[Workbench] pane width load failed');
    }
  }

  Future<void> _persistListPaneWidth(double width) async {
    try {
      final clamped = width
          .clamp(AppLayout.listPaneMinWidth, AppLayout.listPaneMaxWidth)
          .toDouble();
      await AppSettingsStore.update(
        (current) => current.copyWith(listPaneWidth: clamped),
        strict: true,
      );
    } catch (_) {
      debugPrint('[Workbench] pane width save failed');
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loadedFiles) return;
    _loadedFiles = true;
    final c = context.read<RecorderController>();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      c.refreshFilesOnTabEnter();
    });
  }

  /// Prefer real connection/STT status; never keep a stale "正在播放" line.
  static String _idleStatus(RecorderController c, AppLocalizations l) {
    final m = c.statusMessage;
    if (m == null || m.isEmpty) return l.menuStateConnected;
    final kind = c.statusKind;
    if (kind == StatusKind.playing ||
        kind == StatusKind.preparingPlayback ||
        kind == StatusKind.batchOutcome) {
      return l.menuStateConnected;
    }
    return m;
  }

  /// One subtitle line for the connection header.
  ///
  /// The take state wins over link/scan state, so a paused or unknown take is
  /// never described by a stale status message (notably the "实时录音已保存…"
  /// line left after a finished take). Only an offline app with no known
  /// device still asks the user to scan; a bound/remembered device is shown as
  /// a previous connection instead.
  static String? _subtitle(
    RecorderController c,
    RecordingTakeState state,
    AppLocalizations l,
  ) {
    // A queued start is a transport fact, not a take state: it must be visible
    // even while the previous take's view still reads «正在保存».
    // The transport may still be finalizing and will later overwrite
    // statusMessage with 「实时录音已保存…」; the cancellation notice must win
    // until it expires so the user actually sees their press worked.
    if (c.startCancelNotice) return l.homeAutoStartCancelled;
    if (c.startQueued) return l.homeQueuedStartPending;
    // A failed bridge explains why audio never reaches the Mac. It must win
    // over the live-take early return below, otherwise the one scenario A1
    // exists for (device connected + recording + soundcore Work down) is invisible.
    if (c.connected && c.bridgeHealth.isFailed) {
      return c.bridgeHealth.reason;
    }
    switch (state) {
      case RecordingTakeState.live:
        return null;
      case RecordingTakeState.paused:
        return l.commonPaused;
      case RecordingTakeState.unknown:
        return l.menuStateTakeUnknown;
      case RecordingTakeState.finalizing:
        return l.commonSaving;
      case RecordingTakeState.none:
        break;
    }
    if (c.phase == AppPhase.connecting) return l.menuStateConnecting;
    if (!c.connected) {
      if (c.phase == AppPhase.scanning) return l.homeScanningNearby;
      if (c.lastKnownDevice != null) return l.commonLastConnected;
      return l.homeScanToFindDevice;
    }
    // A live stream without a derived view state (realtime active before the
    // status frame arrives) keeps the historical behaviour of no subtitle.
    if (c.isLiveSession) return null;
    if (c.isPlaying) {
      final m = c.statusMessage;
      return c.statusKind == StatusKind.playing && m != null
          ? m
          : l.statusPlaying;
    }
    return _idleStatus(c, l);
  }

  /// Shell-managed selection wins; standalone embedding keeps local state.
  RecordingReference? get _selectedReference => widget.onSelect == null
      ? _localSelectedReference
      : widget.selectedReference;

  void _selectReference(RecordingReference reference) {
    final onSelect = widget.onSelect;
    if (onSelect != null) {
      onSelect(reference);
      return;
    }
    setState(() => _localSelectedReference = reference);
  }

  /// True when the device is connected but the PCM → soundcore Work chain is
  /// not proven end to end.
  ///
  /// Only [BridgeState.starting] stays silent: before the helper has said
  /// anything there is no cause to show yet. Every other state - including a
  /// ready projection whose engine axis is still unknown (`audio profile=` or
  /// `connected to` arrived first) - gets exactly one notice. Settings already
  /// calls that state 「未就绪」; Home must not leave the user with a green
  /// 「已连接」 line and no reason.
  static bool _showBridgeNotice(RecorderController c) {
    final health = c.bridgeHealth;
    if (!c.connected || health.state == BridgeState.starting) return false;
    return !health.endToEndReady;
  }

  /// The same reason/next-step pair the settings page and menu bar render.
  ///
  /// Home hands it to [FilesBody]'s bounded, scrollable header instead of
  /// stacking it above the library: the 45 % header budget then also covers
  /// the bridge notice, so a 720×560 window at 2× text still keeps two full
  /// library rows. [horizontalPadding] stays 0 because [FilesBody.padding]
  /// already insets its header.
  static Widget _bridgeNotice(
    RecorderController c,
    double horizontalPadding,
    AppLocalizations l,
    AppThemeColors colors,
  ) {
    final health = c.bridgeHealth;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        horizontalPadding,
        0,
        horizontalPadding,
        AppSpacing.sm,
      ),
      child: InlineBanner(
        key: const ValueKey('workbench-bridge-notice'),
        title: health.reason,
        message: health.nextStep ?? l.homeBridgeNoticeFallback,
        color: health.isFailed ? colors.danger : colors.warning,
        icon: Icons.info_outline_rounded,
      ),
    );
  }

  /// True when the device is in use but macOS feeds the apps from another
  /// input device.
  ///
  /// Deliberately narrower than the Settings rows: Home only speaks after the
  /// bridge proved end to end, so a cold start cannot flash the notice and it
  /// never stacks on top of the bridge banner. The trigger carries no new
  /// bridge axis — [BridgeHealth.endToEndReady] is unchanged.
  static bool _showInputNotice(RecorderController c) {
    if (!(c.connected || c.recording)) return false;
    if (!c.bridgeHealth.endToEndReady) return false;
    return c.audioInput.needsAttention;
  }

  /// Detect-and-guide, never "fixed": the one-shot switch may be refused in
  /// the sandbox, in which case the controller falls back to System Settings.
  /// The action goes through the controller, never a raw channel.
  static Widget _defaultInputNotice(
    RecorderController c,
    double horizontalPadding,
    AppLocalizations l,
    AppThemeColors colors,
  ) {
    final name = c.audioInput.defaultInputName;
    final message = name == null
        ? l.homeDefaultInputHint
        : l.homeDefaultInputHintCurrent(name);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        horizontalPadding,
        0,
        horizontalPadding,
        AppSpacing.sm,
      ),
      child: InlineBanner(
        key: const ValueKey('workbench-default-input-notice'),
        title: l.homeDefaultInputNoticeTitle,
        message: message,
        color: colors.warning,
        icon: Icons.info_outline_rounded,
        onDetails: () => unawaited(c.fixDefaultInput()),
        detailsLabel: l.menuSetDefaultInput,
      ),
    );
  }

  /// One banner slot: the bridge cause wins, the input hint only fills it when
  /// the bridge is healthy. Both call sites must agree.
  static Widget? _headerNotice(
    RecorderController c,
    double horizontalPadding,
    AppLocalizations l,
    AppThemeColors colors,
  ) {
    if (_showBridgeNotice(c)) {
      return _bridgeNotice(c, horizontalPadding, l, colors);
    }
    if (_showInputNotice(c)) {
      return _defaultInputNotice(c, horizontalPadding, l, colors);
    }
    return null;
  }

  /// One [FilesBody] element for both layouts.
  ///
  /// The wide and narrow branches differ only around the body, never inside
  /// it: its tab, queries, sort and multi-select must survive a resize across
  /// the breakpoint.
  Widget _filesBody(
    RecorderController c, {
    required EdgeInsets padding,
    ValueChanged<RecordingReference>? onSelect,
    RecordingReference? highlightReference,
  }) {
    return KeyedSubtree(
      key: const ValueKey('files'),
      child: FilesBody(
        key: _filesBodyKey,
        padding: padding,
        headerNotice: _headerNotice(c, 0, context.l10n, context.appColors),
        onSelect: onSelect,
        highlightReference: highlightReference,
      ),
    );
  }

  Widget _singleColumn(
    RecorderController c,
    String? subtitle,
    double horizontalPadding,
  ) {
    final macosNarrow = defaultTargetPlatform == TargetPlatform.macOS;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (macosNarrow)
          const WindowDragArea(
            key: ValueKey('window-drag-narrow-home'),
            child: SizedBox(height: AppLayout.narrowTitlebarClearance),
          ),
        WorkbenchHeader(
          subtitle: subtitle,
          horizontalPadding: horizontalPadding,
          onScan: () => showScanDevicesSheet(context),
        ),
        Expanded(
          child: _filesBody(
            c,
            padding: EdgeInsets.fromLTRB(
              horizontalPadding,
              macosNarrow ? 0 : AppSpacing.sm,
              horizontalPadding,
              0,
            ),
          ),
        ),
      ],
    );
  }

  Widget _threePane(RecorderController c, String? subtitle) {
    final detailReference = resolveWorkbenchDetailReference(
      c,
      selected: _selectedReference,
    );
    return WorkbenchSplit(
      width: _listPaneWidth,
      onWidthCommitted: (width) => unawaited(_persistListPaneWidth(width)),
      listPane: Container(
        key: const ValueKey('workbench-list-pane'),
        color: context.appColors.bgList,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            WorkbenchHeader(
              subtitle: subtitle,
              horizontalPadding: AppSpacing.lg,
              onScan: () => showScanDevicesSheet(context),
            ),
            Expanded(
              child: _filesBody(
                c,
                padding: const EdgeInsets.fromLTRB(
                  AppSpacing.lg,
                  AppSpacing.sm,
                  AppSpacing.lg,
                  0,
                ),
                onSelect: _selectReference,
                // The detail pane's reference, so the list can mark the row
                // it is previewing (including the default newest recording).
                highlightReference: detailReference,
              ),
            ),
          ],
        ),
      ),
      detailPane: Container(
        key: const ValueKey('workbench-detail-pane'),
        color: context.appColors.bg,
        child: detailReference == null
            ? const _WorkbenchDetailEmpty()
            : RecordingDetailScreen(
                key: ValueKey('workbench-detail-${detailReference.key}'),
                reference: detailReference,
                embedded: true,
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();
    final l = context.l10n;
    final reference = c.currentRecordingReference;
    final view = reference == null ? null : c.recordingView(reference);
    final state = recordingTakeState(view, unknown: c.deviceTakeMayBeOpen);
    final subtitle = _subtitle(c, state, l);

    // The workbench decision follows the window, not this page's inner
    // width: at 900 the 80 pt rail leaves 820 pt for the three panes.
    final windowWidth = MediaQuery.sizeOf(context).width;
    return AppPageScaffold(
      child: windowWidth >= AppBreakpoints.medium
          ? _threePane(c, subtitle)
          : _singleColumn(c, subtitle, AppSpacing.lg),
    );
  }
}

class _WorkbenchDetailEmpty extends StatelessWidget {
  const _WorkbenchDetailEmpty();

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Stack(
      children: [
        Center(
          child: Container(
            key: const ValueKey('workbench-detail-empty'),
            constraints: const BoxConstraints(maxWidth: 300),
            padding: const EdgeInsets.all(AppSpacing.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.article_outlined,
                  size: 28,
                  color: context.appColors.iconMuted,
                ),
                const SizedBox(height: AppSpacing.sm),
                // No selection cannot be acted on from here, and the empty library
                // list on the left already offers the two real entries; this pane
                // only states what will appear here.
                Text(
                  l.homeDetailEmptyTitle,
                  textAlign: TextAlign.center,
                  style: AppType.sectionTitle.copyWith(color: context.appColors.textPrimary),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l.homeDetailEmptyBody,
                  textAlign: TextAlign.center,
                  style: AppType.secondary.copyWith(color: context.appColors.textMuted),
                ),
              ],
            ),
          ),
        ),
        const Positioned(
          top: 0,
          left: 0,
          right: 0,
          height: AppLayout.titlebarClearance,
          child: WindowDragArea(
            key: ValueKey('window-drag-detail-empty'),
            child: SizedBox.expand(),
          ),
        ),
      ],
    );
  }
}
