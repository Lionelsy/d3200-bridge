import 'package:flutter/foundation.dart'
    show ChangeNotifier, TargetPlatform, defaultTargetPlatform;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../l10n/app_l10n.dart';
import '../state/recorder_controller.dart';
import '../theme/app_tokens.dart';
import 'home/notification_banner.dart';
import 'home/recording_elapsed.dart';
import 'navigation/app_bottom_nav.dart';
import 'navigation/app_navigation_rail.dart';
import 'navigation/app_sidebar.dart';
import 'recording_navigation.dart';
import 'recording_presentation.dart';
import 'screens/device_screen.dart';
import 'screens/home_screen.dart';
import 'screens/recording_detail_screen.dart';
import 'screens/settings_screen.dart';
import 'widgets/scan_sheet.dart';

/// Controller slice rendered by the shell chrome.
///
/// Progress-only recording ticks and live transcript drafts notify the
/// controller every ~150 ms; none of the shell's dock/route decisions depend
/// on them, so the scaffold is not rebuilt on that hot path.
class _AppShellSnapshot {
  const _AppShellSnapshot({
    required this.liveSessionRevision,
    required this.shortcutNavigationRevision,
    required this.current,
    required this.isLiveSession,
    required this.showRecording,
    required this.activeReference,
    required this.showPlayer,
    required this.playing,
    required this.playingAudio,
    required this.detailAutoOpened,
    required this.detailReference,
    required this.detailTakeActive,
    required this.detailTranscribing,
  });

  final int liveSessionRevision;
  final int shortcutNavigationRevision;
  final RecordingReference? current;
  final bool isLiveSession;
  final bool showRecording;
  final RecordingReference? activeReference;
  final bool showPlayer;
  final String? playing;

  /// True while the user is actively playing audio; an auto-opened live detail
  /// page must not return home under a running playback.
  final bool playingAudio;

  /// Top detail route was pushed automatically for a live take.
  final bool detailAutoOpened;
  final RecordingReference? detailReference;

  /// The auto-opened detail still owns an active/finalizing take.
  final bool detailTakeActive;

  /// The auto-opened detail's recording is still being transcribed (local job
  /// or an in-flight live ASR final).
  final bool detailTranscribing;

  bool get detailCanAutoReturn =>
      detailAutoOpened &&
      detailReference != null &&
      !detailTakeActive &&
      !detailTranscribing &&
      !playingAudio;

  static bool _sameReference(
    RecordingReference? a,
    RecordingReference? b,
  ) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return false;
    return a.sessionId == b.sessionId &&
        a.fileId == b.fileId &&
        a.path == b.path;
  }

  @override
  bool operator ==(Object other) =>
      other is _AppShellSnapshot &&
      other.liveSessionRevision == liveSessionRevision &&
      other.shortcutNavigationRevision == shortcutNavigationRevision &&
      _sameReference(other.current, current) &&
      other.isLiveSession == isLiveSession &&
      other.showRecording == showRecording &&
      _sameReference(other.activeReference, activeReference) &&
      other.showPlayer == showPlayer &&
      other.playing == playing &&
      other.playingAudio == playingAudio &&
      other.detailAutoOpened == detailAutoOpened &&
      _sameReference(other.detailReference, detailReference) &&
      other.detailTakeActive == detailTakeActive &&
      other.detailTranscribing == detailTranscribing;

  @override
  int get hashCode => Object.hash(
    liveSessionRevision,
    shortcutNavigationRevision,
    current?.key,
    current?.path,
    isLiveSession,
    showRecording,
    activeReference?.key,
    activeReference?.path,
    showPlayer,
    playing,
    playingAudio,
    detailAutoOpened,
    detailReference?.key,
    detailReference?.path,
    detailTakeActive,
    detailTranscribing,
  );
}

bool _sameRecordingReference(
  RecordingReference? left,
  RecordingReference? right,
) {
  if (identical(left, right)) return true;
  if (left == null || right == null) return false;
  return left.sessionId == right.sessionId &&
      left.fileId == right.fileId &&
      left.path == right.path;
}

/// Controller slice rendered by the activity bar.
class _ActiveRecordingBarSnapshot {
  const _ActiveRecordingBarSnapshot({
    required this.state,
    required this.online,
    required this.recording,
    required this.recordingPaused,
    required this.canPause,
    required this.canResume,
    required this.canStop,
    required this.hasElapsed,
    required this.takeReadOnly,
    required this.deviceButtonTake,
  });

  final RecordingTakeState state;
  final bool online;
  final bool recording;
  final bool recordingPaused;
  final bool canPause;
  final bool canResume;
  final bool canStop;
  final bool hasElapsed;
  final bool takeReadOnly;
  final bool deviceButtonTake;

  @override
  bool operator ==(Object other) =>
      other is _ActiveRecordingBarSnapshot &&
      other.state == state &&
      other.online == online &&
      other.recording == recording &&
      other.recordingPaused == recordingPaused &&
      other.canPause == canPause &&
      other.canResume == canResume &&
      other.canStop == canStop &&
      other.hasElapsed == hasElapsed &&
      other.takeReadOnly == takeReadOnly &&
      other.deviceButtonTake == deviceButtonTake;

  @override
  int get hashCode => Object.hash(
    state,
    online,
    recording,
    recordingPaused,
    canPause,
    canResume,
    canStop,
    hasElapsed,
    takeReadOnly,
    deviceButtonTake,
  );
}

/// Cross-widget navigation requests raised outside the shell, such as the
/// native menu-bar gear. Each [openSettings] call bumps [settingsRevision];
/// the shell follows every revision it has not handled yet.
class ShellNavigationRequests extends ChangeNotifier {
  static const int settingsTabIndex = 2;

  int _settingsRevision = 0;

  int get settingsRevision => _settingsRevision;

  void openSettings() {
    _settingsRevision++;
    notifyListeners();
  }
}

class AppShell extends StatefulWidget {
  const AppShell({super.key, this.requests});

  /// Optional external requests (the menu-bar gear). Null keeps the shell
  /// self-contained.
  final ShellNavigationRequests? requests;

  @override
  State<AppShell> createState() => _AppShellState();
}

class _AppShellState extends State<AppShell> {
  final _navigator = GlobalKey<NavigatorState>();
  late final _routes = _RecordingRouteObserver(_routeChanged);
  int _index = 0;
  int _handledLiveRevision = 0;

  /// Subscribed [ShellNavigationRequests] and the last revision handled.
  ShellNavigationRequests? _shellRequests;
  int _handledSettingsRevision = 0;

  /// Launch focus anchor. It sits before every ordered region (but is skipped
  /// after the first Tab), so the first Tab follows the declared order — the
  /// navigation in wide/medium windows, the content in narrow ones — rather
  /// than the nested Navigator's library route grabbing focus first.
  final FocusNode _focusAnchor = FocusNode(
    debugLabel: 'shell-focus-anchor',
    skipTraversal: true,
  );

  /// Tracks the navigation form so a breakpoint change resets keyboard focus
  /// to the ordered launch anchor instead of restoring focus into the content
  /// pane.
  AppNavigationMode? _lastNavMode;

  /// Menu bar / external start navigation. The app has no in-app keyboard
  /// shortcuts; this only follows a start requested outside the workbench.
  int _handledExternalStartRevision = 0;

  /// Presence edge watcher for the narrow local-transcription signal. The
  /// controller only notifies on job start/finish; listening to the presence
  /// edge keeps a fake or racing signal from stranding the auto-opened page.
  RecorderController? _localJobController;
  Listenable? _localJobListenable;
  bool _hadLocalTranscriptionJob = false;

  /// One post-frame auto-return at a time.
  bool _autoReturnScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final c = context.read<RecorderController>();
    if (!identical(c, _localJobController)) {
      _localJobListenable?.removeListener(_onLocalTranscriptionChanged);
      _localJobController = c;
      final listenable = c.localTranscription;
      _localJobListenable = listenable;
      _hadLocalTranscriptionJob = listenable.value != null;
      listenable.addListener(_onLocalTranscriptionChanged);
    }
    _syncShellRequests();
  }

  @override
  void didUpdateWidget(covariant AppShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.requests, widget.requests)) {
      _syncShellRequests();
    }
  }

  /// Follows the external navigation requests. A revision raised before the
  /// shell subscribed is honoured here, at subscribe time; handled revisions
  /// belong to the subscribed instance, so a replacement starts from zero.
  void _syncShellRequests() {
    final requests = widget.requests;
    if (identical(requests, _shellRequests)) return;
    _shellRequests?.removeListener(_onSettingsRequested);
    _shellRequests = requests;
    _handledSettingsRevision = 0;
    requests?.addListener(_onSettingsRequested);
    if (requests != null && requests.settingsRevision != 0) {
      _onSettingsRequested();
    }
  }

  void _onSettingsRequested() {
    final requests = _shellRequests;
    if (requests == null || !mounted) return;
    if (requests.settingsRevision == _handledSettingsRevision) return;
    _handledSettingsRevision = requests.settingsRevision;
    _openSettingsTab();
  }

  /// Selects the Settings tab. Outside a frame this runs synchronously; while
  /// a frame is being produced it waits for the post-frame callback and makes
  /// sure a frame is scheduled.
  void _openSettingsTab() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      _selectTab(ShellNavigationRequests.settingsTabIndex);
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _selectTab(ShellNavigationRequests.settingsTabIndex);
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  void _onLocalTranscriptionChanged() {
    if (!mounted) return;
    final c = _localJobController;
    if (c == null) return;
    final has = c.localTranscription.value != null;
    if (has == _hadLocalTranscriptionJob) return;
    _hadLocalTranscriptionJob = has;
    setState(() {});
  }

  @override
  void dispose() {
    _shellRequests?.removeListener(_onSettingsRequested);
    _shellRequests = null;
    _localJobListenable?.removeListener(_onLocalTranscriptionChanged);
    _localJobListenable = null;
    _localJobController = null;
    _focusAnchor.dispose();
    super.dispose();
  }

  /// W1-C: the shell owns the wide/medium workbench selection so it knows what
  /// the embedded detail pane is showing and never stacks a second dock/transport
  /// on top of it.
  RecordingReference? _selectedReference;

  void _selectReference(RecordingReference reference) {
    setState(() => _selectedReference = reference);
  }

  void _routeChanged() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  bool _sameRecording(RecordingReference? left, RecordingReference? right) {
    if (left == null || right == null) return false;
    if (left.key == right.key) return true;
    final controller = context.read<RecorderController>();
    final leftData = controller.recordingView(left);
    final rightData = controller.recordingView(right);
    return leftData.reference.key == rightData.reference.key ||
        leftData.reference.fileId != null &&
            leftData.reference.fileId == rightData.reference.fileId ||
        leftData.path != null && leftData.path == rightData.path;
  }

  /// Opens one recording detail route. Stack depth is capped at one detail
  /// page: opening another recording first removes any older detail route so
  /// consecutive takes can never stack up.
  void _openRecording(
    RecordingReference reference, {
    bool autoOpened = false,
  }) {
    final navigator = _navigator.currentState;
    if (navigator == null) return;
    if (_sameRecording(_routes.visibleReference, reference)) {
      final top = _routes.routes.lastOrNull;
      if (!autoOpened && top is _RecordingDetailRoute && top.autoOpened) {
        top.autoOpened = false;
        _routeChanged();
      }
      return;
    }
    final existing = _routes.routes
        .where((route) {
          if (route is _RecordingDetailRoute) {
            return _sameRecording(route.reference, reference);
          }
          final args = route.settings.arguments;
          return args is RecordingReference &&
              _sameRecording(args, reference);
        })
        .firstOrNull;
    if (existing != null) {
      if (!autoOpened && existing is _RecordingDetailRoute) {
        existing.autoOpened = false;
      }
      navigator.popUntil((route) => route == existing);
      _routeChanged();
      return;
    }
    late final _RecordingDetailRoute route;
    route = _RecordingDetailRoute(
      reference: reference,
      autoOpened: autoOpened,
      onUserInteraction: () {
        if (!route.autoOpened) return;
        route.autoOpened = false;
        _routeChanged();
      },
    );
    if (_routes.routes.length > 1) {
      navigator.pushAndRemoveUntil(route, (r) => r.isFirst);
    } else {
      navigator.push(route);
    }
  }

  void _selectTab(int index) {
    // The wide/medium navigation stays visible while a detail route is open.
    // Switching tabs must leave that route first, or the new page stays hidden
    // underneath the detail screen.
    if (_routes.routes.length > 1) {
      _navigator.currentState?.popUntil((route) => route.isFirst);
    }
    setState(() => _index = index);
    final c = context.read<RecorderController>();
    if (index == 0) c.refreshFilesOnTabEnter();
    if (index == 1) c.refreshInfoOnDeviceTabEnter();
  }

  _AppShellSnapshot _snapshotOf(
    BuildContext context,
    RecorderController c,
  ) {
    final visible = _routes.visibleReference;
    final detailVisible = _routes.routes.length > 1;
    // W1-C: when wide/medium Home is showing, the third pane owns the active
    // take's controls and the playing track's transport. Resolve the same
    // reference Home renders so the dock cannot duplicate it. A pushed detail
    // route covers Home, so the dock logic falls back to the visible route.
    final workbenchHome =
        _index == 0 &&
        !detailVisible &&
        MediaQuery.sizeOf(context).width >= AppBreakpoints.medium;
    final detailReference = workbenchHome
        ? resolveWorkbenchDetailReference(c, selected: _selectedReference)
        : null;
    final detailPath = detailReference == null
        ? null
        : c.recordingView(detailReference).path;
    final current = c.currentRecordingReference;
    // Show the bar for every take the shell can still act on — live, paused,
    // unknown (a dropped take the device may still hold) and finalizing — not
    // only while `isLiveSession` is true. Legacy views that only set `live`,
    // `paused`, `finalizing` or `audioLocked` keep working through the shared
    // derived state. The embedded detail already shows that take's controls.
    final currentView = current == null ? null : c.recordingView(current);
    final showRecording =
        shouldShowActiveRecordingBar(
          currentView,
          unknown: c.deviceTakeMayBeOpen,
        ) &&
        !_sameRecording(current, visible) &&
        !(workbenchHome && _sameRecording(current, detailReference));
    final activeReference = showRecording ? currentView?.reference : null;
    final playing = c.playingPath;
    final showPlayer =
        c.hasLoadedTrack &&
        playing != null &&
        (visible == null || c.recordingView(visible).path != playing) &&
        !(workbenchHome && detailPath == playing);
    // Narrow auto-opened live detail: track whether its take is still active
    // or transcribing so the shell can return to the main page once saved.
    final topRoute = detailVisible ? _routes.routes.lastOrNull : null;
    final autoDetail = topRoute is _RecordingDetailRoute && topRoute.autoOpened
        ? topRoute
        : null;
    RecordingReference? autoDetailReference;
    var detailTakeActive = false;
    var detailTranscribing = false;
    if (autoDetail != null) {
      final view = c.recordingView(autoDetail.reference);
      final resolved = view.reference;
      autoDetailReference = resolved;
      final state = recordingTakeState(
        view,
        unknown: c.deviceTakeMayBeOpenFor(resolved),
      );
      final sameAsCurrent =
          current != null && _sameRecordingReference(current, resolved);
      detailTakeActive =
          state != RecordingTakeState.none ||
          (sameAsCurrent && (c.recording || c.recordingPaused));
      detailTranscribing = c.isTranscribingReference(resolved);
    }
    return _AppShellSnapshot(
      liveSessionRevision: c.liveSessionRevision,
      shortcutNavigationRevision: c.shortcutNavigationRevision,
      current: current,
      isLiveSession: c.isLiveSession,
      showRecording: showRecording,
      activeReference: activeReference,
      showPlayer: showPlayer,
      playing: playing,
      playingAudio: c.isPlaying,
      detailAutoOpened: autoDetail != null,
      detailReference: autoDetailReference,
      detailTakeActive: detailTakeActive,
      detailTranscribing: detailTranscribing,
    );
  }

  /// Returns a narrow auto-opened live detail page to the main page once its
  /// take ended, its transcription is saved (or was never enabled), and the
  /// user is not playing audio. Manual detail pages never auto-return.
  void _scheduleAutoReturn() {
    if (_autoReturnScheduled) return;
    _autoReturnScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _autoReturnScheduled = false;
      if (!mounted) return;
      // Never auto-pop while a root modal dialog/sheet or a nested popup route
      // (e.g. the overflow menu) is open above the detail page.
      final shellRoute = ModalRoute.of(context);
      if (shellRoute != null && !shellRoute.isCurrent) return;
      final navigator = _navigator.currentState;
      if (navigator == null || _routes.routes.length <= 1) return;
      final top = _routes.routes.last;
      if (!identical(_routes.topRoute, top)) return;
      if (top is! _RecordingDetailRoute || !top.autoOpened) return;
      if (MediaQuery.sizeOf(context).width >= AppBreakpoints.medium) return;
      final c = context.read<RecorderController>();
      if (c.isPlaying) return;
      final view = c.recordingView(top.reference);
      final resolved = view.reference;
      final state = recordingTakeState(
        view,
        unknown: c.deviceTakeMayBeOpenFor(resolved),
      );
      final current = c.currentRecordingReference;
      final sameAsCurrent =
          current != null && _sameRecordingReference(current, resolved);
      if (state != RecordingTakeState.none ||
          (sameAsCurrent && (c.recording || c.recordingPaused))) {
        return;
      }
      if (c.isTranscribingReference(resolved)) return;
      navigator.popUntil((route) => route.isFirst);
      setState(() => _selectedReference = resolved);
    });
  }

  @override
  Widget build(BuildContext context) {
    return Selector<RecorderController, _AppShellSnapshot>(
      selector: (context, c) => _snapshotOf(context, c),
      builder: (context, s, _) => _buildShell(context, s),
    );
  }

  Widget _buildShell(BuildContext context, _AppShellSnapshot s) {
    // The root Navigator's route hosting the shell. A root modal route
    // (dialog, modal sheet) covering it makes `isCurrent` false.
    final shellRoute = ModalRoute.of(context);
    final c = context.read<RecorderController>();
    final current = s.current;
    final newLive = s.liveSessionRevision != _handledLiveRevision;
    final width = MediaQuery.sizeOf(context).width;
    final wide = width >= AppBreakpoints.medium;
    // A start from the menu bar (or another external control) navigates the
    // workbench home even though it is no longer a keyboard shortcut.
    final externalStart =
        s.shortcutNavigationRevision != _handledExternalStartRevision;
    if (newLive || externalStart) {
      _handledLiveRevision = s.liveSessionRevision;
      _handledExternalStartRevision = s.shortcutNavigationRevision;
      if (wide) {
        // Wide/medium workbench: any tab returns to Home and shows the take
        // in the third pane; never push a full-screen detail route over it.
        final target = current;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _navigator.currentState?.popUntil((route) => route.isFirst);
          setState(() {
            _index = 0;
            _selectedReference = target;
          });
          context.read<RecorderController>().refreshFilesOnTabEnter();
        });
      } else if (current != null && (newLive || s.isLiveSession)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _openRecording(current, autoOpened: true);
        });
      } else if (externalStart) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _navigator.currentState?.popUntil((route) => route.isFirst);
          setState(() => _index = 0);
        });
      }
    }
    if (!wide && s.detailCanAutoReturn) _scheduleAutoReturn();
    final detailVisible = _routes.routes.length > 1;
    final showRecording = s.showRecording;
    final activeReference = s.activeReference;
    final playing = s.playing;
    final showPlayer = s.showPlayer;

    return RecordingNavigation(
      onOpen: _openRecording,
      tabIndex: _index,
      selectedReference: _selectedReference,
      onSelect: _selectReference,
      child: PopScope(
        canPop: !detailVisible,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _navigator.currentState?.maybePop();
        },
        child: LayoutBuilder(
          builder: (context, constraints) {
            final navMode = AppBreakpoints.navigationModeFor(
              constraints.maxWidth,
            );
            if (_lastNavMode != null && _lastNavMode != navMode) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                // Only reset focus while the shell's own page owns the
                // keyboard: a covering root modal route, a pushed detail
                // route, or a nested popup route keeps its own focus.
                if (shellRoute != null && !shellRoute.isCurrent) return;
                if (!_routes.shellPageOnTop) return;
                _focusAnchor.requestFocus();
              });
            }
            _lastNavMode = navMode;
            // Explicit keyboard order: navigation first in wide/medium
            // layouts, then the content, then the dock (active bar, compact
            // player, bottom navigation). Narrow layouts only put the dock's
            // navigation in the bottom slot, so content is visited before it.
            return FocusTraversalGroup(
              policy: OrderedTraversalPolicy(),
              child: Scaffold(
                body: Stack(
                  children: [
                    Positioned.fill(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          // Focus anchor for the initial Tab stop (order -1);
                          // skipped afterwards so it is not a Tab stop.
                          FocusTraversalOrder(
                            order: const NumericFocusOrder(-1),
                            child: Focus(
                              focusNode: _focusAnchor,
                              autofocus: true,
                              skipTraversal: true,
                              includeSemantics: false,
                              child: const SizedBox.shrink(),
                            ),
                          ),
                          if (navMode == AppNavigationMode.sidebar)
                            FocusTraversalOrder(
                              order: const NumericFocusOrder(0),
                              child: AppSidebar(
                                index: _index,
                                onSelect: _selectTab,
                              ),
                            ),
                          if (navMode == AppNavigationMode.rail)
                            FocusTraversalOrder(
                              order: const NumericFocusOrder(0),
                              child: AppNavigationRail(
                                index: _index,
                                onSelect: _selectTab,
                              ),
                            ),
                          Expanded(
                            child: FocusTraversalOrder(
                              order: const NumericFocusOrder(1),
                              // The nested Navigator otherwise scopes the
                              // sibling rail/sidebar out of the accessibility
                              // tree. An explicit container keeps the
                              // navigation items reachable by assistive
                              // technology in every breakpoint.
                              child: Semantics(
                                container: true,
                                explicitChildNodes: true,
                                child: Navigator(
                                  key: _navigator,
                                  observers: [_routes],
                                  onGenerateRoute: (_) =>
                                      MaterialPageRoute<void>(
                                        settings: const RouteSettings(
                                          name: 'library',
                                        ),
                                        // The shell's ordered traversal owns
                                        // the first Tab stop (navigation in
                                        // wide/medium windows, content in narrow
                                        // ones). The initial library route must
                                        // not steal focus into the content
                                        // scope before navigation can be
                                        // reached; routes pushed later keep
                                        // the default focus request.
                                        requestFocus: false,
                                        builder: (_) => const _ShellPages(),
                                      ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Positioned(
                      top: defaultTargetPlatform == TargetPlatform.macOS
                          ? AppLayout.titlebarClearance
                          : 0,
                      left: 0,
                      right: 0,
                      child: const NotificationBannerHost(),
                    ),
                  ],
                ),
                // One dock: background and bottom inset are owned here, so
                // the activity bar, compact player and bottom navigation
                // stack as a single surface instead of three bordered
                // containers. A non-null empty dock still removes the bottom
                // MediaQuery padding from the nested route; detail pages own
                // their safe area when there are no shared controls below
                // them.
                bottomNavigationBar:
                    detailVisible && !showRecording && !showPlayer
                    ? null
                    : FocusTraversalOrder(
                        order: const NumericFocusOrder(2),
                        child: Material(
                          color: context.appColors.bgCard,
                          child: SafeArea(
                            top: false,
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (activeReference != null)
                                  _ActiveRecordingBar(
                                    onOpen: () =>
                                        _openRecording(activeReference),
                                  ),
                                if (showPlayer && playing != null)
                                  _CompactPlayer(
                                    onOpen: () => _openRecording(
                                      RecordingReference(
                                        fileId: c.fileIdFromPath(playing),
                                        path: playing,
                                      ),
                                    ),
                                  ),
                                if (!detailVisible &&
                                    navMode == AppNavigationMode.bottom)
                                  AppBottomNav(
                                    index: _index,
                                    onSelect: _selectTab,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
              ),
            );
          },
        ),
      ),
    );
  }
}

// The shell route reads the inherited index because Navigator retains its route
// builder while tabs change. IndexedStack keeps each page and scroll position.
class _ShellPages extends StatelessWidget {
  const _ShellPages();
  @override
  Widget build(BuildContext context) {
    final navigation = context
        .dependOnInheritedWidgetOfExactType<RecordingNavigation>()!;
    return IndexedStack(
      index: navigation.tabIndex,
      children: [
        HomeScreen(
          selectedReference: navigation.selectedReference,
          onSelect: navigation.onSelect,
        ),
        const DeviceScreen(),
        const SettingsScreen(),
      ],
    );
  }
}

class _RecordingDetailRoute extends MaterialPageRoute<void> {
  _RecordingDetailRoute({
    required this.reference,
    required this.autoOpened,
    required VoidCallback onUserInteraction,
  }) : super(
         settings: RouteSettings(
           name: 'recording/${reference.key}',
           arguments: reference,
         ),
         builder: (_) => RecordingDetailScreen(
           reference: reference,
           onUserInteraction: onUserInteraction,
         ),
       );

  final RecordingReference reference;
  bool autoOpened;
}

class _RecordingRouteObserver extends NavigatorObserver {
  _RecordingRouteObserver(this.changed);
  final VoidCallback changed;

  /// Page routes only (library first, detail last). `length > 1` means a
  /// detail route covers the shell pages.
  final List<Route<dynamic>> routes = [];

  /// Every route on the nested navigator in stack order, including
  /// [PopupRoute]s such as popup menus and bottom sheets. The last entry owns
  /// the keyboard.
  final List<Route<dynamic>> _stack = [];

  Route<dynamic>? get topRoute => _stack.lastOrNull;

  /// True while the shell's initial library page is the only route on the
  /// nested navigator: no pushed detail page and no [PopupRoute] (bottom
  /// sheet, popup menu) is covering it.
  bool get shellPageOnTop {
    if (_stack.length != 1 || routes.isEmpty) return false;
    return identical(_stack.first, routes.first);
  }

  RecordingReference? get visibleReference {
    final value = routes.lastOrNull?.settings.arguments;
    return value is RecordingReference ? value : null;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.add(route);
    if (route is PageRoute) routes.add(route);
    changed();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    routes.remove(route);
    changed();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _stack.remove(route);
    routes.remove(route);
    changed();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    final index = oldRoute == null ? -1 : routes.indexOf(oldRoute);
    if (index >= 0) {
      if (newRoute == null) {
        routes.removeAt(index);
      } else {
        routes[index] = newRoute;
      }
    }
    final stackIndex = oldRoute == null ? -1 : _stack.indexOf(oldRoute);
    if (stackIndex >= 0) {
      if (newRoute == null) {
        _stack.removeAt(stackIndex);
      } else {
        _stack[stackIndex] = newRoute;
      }
    }
    changed();
  }
}

class _ActiveRecordingBar extends StatelessWidget {
  const _ActiveRecordingBar({required this.onOpen});
  final VoidCallback onOpen;

  _ActiveRecordingBarSnapshot _snapshotOf(RecorderController c) {
    final reference = c.currentRecordingReference;
    final view = reference == null ? null : c.recordingView(reference);
    final state = recordingTakeState(view, unknown: c.deviceTakeMayBeOpen);
    return _ActiveRecordingBarSnapshot(
      state: state,
      online: c.connected,
      recording: c.recording,
      recordingPaused: c.recordingPaused,
      canPause: c.canPauseRecording,
      canResume: c.canResumeRecording,
      canStop: c.canStopRecording,
      hasElapsed: c.activeTakeElapsed != null,
      takeReadOnly: c.activeTakeReadOnly,
      deviceButtonTake: c.isDeviceButtonTake,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Selector<RecorderController, _ActiveRecordingBarSnapshot>(
      selector: (_, c) => _snapshotOf(c),
      builder: (context, s, _) => _buildBar(context, s),
    );
  }

  Widget _buildBar(
    BuildContext context,
    _ActiveRecordingBarSnapshot s,
  ) {
    final c = context.read<RecorderController>();
    final l = context.l10n;
    final state = s.state;
    final online = s.online;
    final readOnlyReason = s.takeReadOnly
        ? (s.deviceButtonTake
              ? l.deviceTakeReadOnly
              : l.takeUnconfirmedReadOnly)
        : null;

    // A dropped link cannot resume or stop the device-owned take, so the only
    // actionable entry for a paused/unknown take is reconnecting. A live take
    // keeps its pause control because the local stream is still buffered.
    final showConnect =
        !online &&
        (state == RecordingTakeState.paused ||
            state == RecordingTakeState.unknown);
    final showPause = state == RecordingTakeState.live && s.recording;
    final showResume = online && state == RecordingTakeState.paused;
    // Stop is visible whenever the take needs an explicit end; the capability
    // getter decides whether it can be pressed (busy / finalizing / offline).
    final showStop =
        online &&
        (state == RecordingTakeState.paused ||
            state == RecordingTakeState.unknown ||
            (state == RecordingTakeState.live &&
                (s.recording || s.recordingPaused)));

    final label = TextButton.icon(
      onPressed: onOpen,
      style: TextButton.styleFrom(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.sm,
          vertical: AppSpacing.xs,
        ),
      ),
      icon: Icon(
        Icons.mic_rounded,
        color: state == RecordingTakeState.live
            ? context.appColors.record
            : context.appColors.textMuted,
      ),
      label: Align(
        alignment: Alignment.centerLeft,
        child: RecordingBarLabel(controller: c, state: state),
      ),
    );

    final actions = <Widget>[
      if (showConnect)
        TextButton.icon(
          key: const ValueKey('active-recording-bar-connect'),
          onPressed: () => showScanDevicesSheet(context),
          icon: const Icon(Icons.radar_rounded),
          label: Text(l.menuConnectDevice),
        ),
      if (showPause)
        IconButton(
          key: const ValueKey('active-recording-bar-pause'),
          tooltip: readOnlyReason ?? l.menuPauseRecording,
          onPressed: s.canPause ? c.pauseRecord : null,
          icon: const Icon(Icons.pause_rounded),
        ),
      if (showResume)
        _readOnlyReasonTooltip(
          readOnlyReason,
          TextButton.icon(
            key: const ValueKey('active-recording-bar-resume'),
            onPressed: s.canResume ? c.resumeRecord : null,
            icon: const Icon(Icons.play_arrow_rounded),
            label: Text(l.commonResume),
          ),
        ),
      if (showStop)
        IconButton(
          key: const ValueKey('active-recording-bar-stop'),
          tooltip: readOnlyReason ?? l.menuStopRecording,
          // Ending a take is a recording action, not a destructive delete;
          // keep the record red while `danger` stays on delete/error. The
          // disabled state falls back to the muted foreground so an
          // unavailable stop does not still look active.
          style: IconButton.styleFrom(
            foregroundColor: context.appColors.record,
            disabledForegroundColor: context.appColors.textMuted,
          ),
          onPressed: s.canStop ? c.stopRecord : null,
          icon: const Icon(Icons.stop_rounded),
        ),
    ];

    return Container(
      key: const ValueKey('active-recording-bar'),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.sm,
        vertical: AppLayout.activeRecordingBarVerticalPadding,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Large text or a narrow window: give the label the full width and
          // move the controls to their own wrapping line instead of squeezing
          // a 2x label between icon buttons.
          final stacked =
              actions.isNotEmpty &&
              (constraints.maxWidth < 300 ||
                  MediaQuery.textScalerOf(context).scale(1) > 1.3);
          if (!stacked) {
            return Row(
              children: [
                Expanded(child: label),
                ...actions,
              ],
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              label,
              if (actions.isNotEmpty)
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: AppSpacing.sm,
                    runSpacing: AppSpacing.xs,
                    children: actions,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

/// Wraps a bar action in the read-only reason tooltip; a controllable take
/// keeps its plain action without a tooltip.
Widget _readOnlyReasonTooltip(String? reason, Widget child) =>
    reason == null ? child : Tooltip(message: reason, child: child);

class _CompactPlayer extends StatelessWidget {
  const _CompactPlayer({required this.onOpen});
  final VoidCallback onOpen;

  static ({String? path, String title, bool isPlaying}) _snapshotOf(
    RecorderController c,
  ) {
    final path = c.playingPath;
    final title = path == null
        ? ''
        : c
              .recordingView(
                RecordingReference(fileId: c.fileIdFromPath(path), path: path),
              )
              .title;
    return (path: path, title: title, isPlaying: c.isPlaying);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<
      RecorderController,
      ({String? path, String title, bool isPlaying})
    >(
      selector: (_, c) => _snapshotOf(c),
      builder: (context, s, _) {
        final c = context.read<RecorderController>();
        final path = s.path;
        final title = path == null ? l.commonRecordingTitle : s.title;
    return Row(
      key: const ValueKey('compact-player'),
      children: [
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: InkWell(
            onTap: onOpen,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
              child: Tooltip(
                message: title,
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppType.rowTitle,
                ),
              ),
            ),
          ),
        ),
        IconButton(
          tooltip: s.isPlaying
              ? l.commonPausePlayback
              : l.commonResumePlayback,
          onPressed: c.togglePlayPause,
          icon: Icon(
            s.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
          ),
        ),
        IconButton(
          tooltip: l.shellClosePlayer,
          onPressed: c.stopPlayback,
          icon: const Icon(Icons.close_rounded),
        ),
      ],
    );
      },
    );
  }
}
