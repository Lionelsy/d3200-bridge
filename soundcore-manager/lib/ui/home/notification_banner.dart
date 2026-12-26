import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';
import '../../platform/main_window_visibility.dart';
import '../../platform/system_notification.dart';
import '../../theme/app_tokens.dart';

/// In-window alert banner overlay.
///
/// Subscribes to the notification event stream locally and shows one compact
/// banner at a time (up to eight more queued FIFO, oldest evicted first),
/// dismissing itself after five seconds. It never notifies the recorder
/// controller or shows/activates a native window: when the app lifecycle says
/// the window is hidden, paused or detached, or the native visibility signal
/// says the main window is not visible, the current alert and queue are
/// dropped, arrivals are ignored, and becoming visible again starts clean
/// instead of replaying old alerts. When native visibility is unknown the
/// app lifecycle decides alone.
class NotificationBannerHost extends StatefulWidget {
  const NotificationBannerHost({super.key, this.visibility});

  /// Test-only override of the window-visibility signal; production resolves
  /// the process-wide service.
  final MainWindowVisibility? visibility;

  @override
  State<NotificationBannerHost> createState() => _NotificationBannerHostState();
}

class _NotificationBannerHostState extends State<NotificationBannerHost>
    with WidgetsBindingObserver {
  static const Duration autoDismiss = Duration(seconds: 5);
  static const int _maxQueue = 8;

  StreamSubscription<AppNotificationEvent>? _subscription;
  AppNotificationEvent? _current;
  final List<AppNotificationEvent> _queue = <AppNotificationEvent>[];
  Timer? _timer;
  late final MainWindowVisibility _visibility;
  bool _lifecycleVisible = true;
  bool? _nativeVisible;
  int _timerGeneration = 0;

  bool get _windowVisibleNow => _lifecycleVisible && _nativeVisible != false;

  static bool _isVisible(AppLifecycleState? state) {
    if (state == null) return true;
    return state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  @override
  void initState() {
    super.initState();
    _lifecycleVisible = _isVisible(WidgetsBinding.instance.lifecycleState);
    _visibility = widget.visibility ?? MainWindowVisibility.instance;
    _visibility.attach();
    _nativeVisible = _visibility.visibility.value;
    _visibility.visibility.addListener(_onNativeVisibilitySignal);
    WidgetsBinding.instance.addObserver(this);
    _subscription = SystemNotifications.instance.events.listen(
      _onEvent,
      onError: (Object _) {},
    );
    unawaited(_readInitialVisibility());
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _subscription = null;
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _timer = null;
    _timerGeneration++;
    _visibility.visibility.removeListener(_onNativeVisibilitySignal);
    _visibility.detach();
    super.dispose();
  }

  Future<void> _readInitialVisibility() async {
    final value = await _visibility.read();
    if (!mounted || value == null) return;
    _applyNativeVisibility(value);
  }

  void _onNativeVisibilitySignal() {
    _applyNativeVisibility(_visibility.visibility.value);
  }

  void _applyNativeVisibility(bool? value) {
    final wasVisible = _windowVisibleNow;
    _nativeVisible = value;
    final isVisible = _windowVisibleNow;
    if (wasVisible == isVisible) return;
    if (!isVisible) _dropForHidden();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible = _windowVisibleNow;
    _lifecycleVisible = _isVisible(state);
    final isVisible = _windowVisibleNow;
    if (wasVisible && !isVisible) _dropForHidden();
  }

  void _dropForHidden() {
    _timer?.cancel();
    _timer = null;
    _timerGeneration++;
    _current = null;
    _queue.clear();
    if (mounted) setState(() {});
  }

  void _onEvent(AppNotificationEvent event) {
    if (!_windowVisibleNow || !mounted) return;
    if (_current == null) {
      setState(() => _current = event);
      _armTimer();
      return;
    }
    _queue.add(event);
    if (_queue.length > _maxQueue) {
      _queue.removeAt(0);
    }
  }

  void _armTimer() {
    _timer?.cancel();
    final generation = ++_timerGeneration;
    _timer = Timer(autoDismiss, () => _onTimer(generation));
  }

  void _onTimer(int generation) {
    if (!mounted || generation != _timerGeneration || !_windowVisibleNow) {
      return;
    }
    _advance();
  }

  void _advance() {
    _timer?.cancel();
    _timer = null;
    _timerGeneration++;
    if (!mounted) return;
    setState(() {
      _current = _queue.isNotEmpty ? _queue.removeAt(0) : null;
    });
    if (_current != null) _armTimer();
  }

  static IconData _iconFor(AppNotificationKind kind) => switch (kind) {
    AppNotificationKind.recordingDisconnected => Icons.link_off_rounded,
    AppNotificationKind.lowBattery => Icons.battery_alert_rounded,
    AppNotificationKind.bridgeUnhealthy => Icons.warning_amber_rounded,
    AppNotificationKind.transcriptionDone =>
      Icons.check_circle_outline_rounded,
    AppNotificationKind.inputGuardPaused => Icons.pause_circle_outline_rounded,
  };

  static Color _colorFor(AppNotificationKind kind, AppThemeColors colors) =>
      switch (kind) {
        AppNotificationKind.recordingDisconnected => colors.record,
        AppNotificationKind.lowBattery => colors.warning,
        AppNotificationKind.bridgeUnhealthy => colors.warning,
        AppNotificationKind.transcriptionDone => colors.accent,
        AppNotificationKind.inputGuardPaused => colors.warning,
      };

  static String _formatTime(DateTime time) {
    final local = time.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(local.hour)}:${two(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final event = _current;
    if (event == null) return const SizedBox.shrink();
    final l = context.l10n;
    final time = _formatTime(event.time);
    final isMacOS = defaultTargetPlatform == TargetPlatform.macOS;
    return Material(
      key: const ValueKey('app-notification-banner'),
      color: context.appColors.bgCard,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: isMacOS
                ? BorderSide(color: context.appColors.border)
                : BorderSide.none,
            bottom: BorderSide(color: context.appColors.border),
          ),
        ),
        child: SafeArea(
          top: !isMacOS,
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  _iconFor(event.kind),
                  size: 18,
                  color: _colorFor(event.kind, context.appColors),
                ),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Semantics(
                    liveRegion: true,
                    container: true,
                    label: l.homeNotificationBannerSemantics(
                      event.title,
                      event.body,
                      time,
                    ),
                    child: ExcludeSemantics(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Tooltip(
                            message: event.title,
                            child: Text(
                              event.title,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
                            ),
                          ),
                          const SizedBox(height: AppSpacing.xxs),
                          Tooltip(
                            message: event.body,
                            child: Text(
                              event.body,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: AppType.body.copyWith(color: context.appColors.textPrimary),
                            ),
                          ),
                          const SizedBox(height: AppSpacing.xxs),
                          Text(
                            time,
                            key: const ValueKey('notification-banner-time'),
                            style: AppType.meta.copyWith(color: context.appColors.textMuted),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('notification-banner-close'),
                  tooltip: l.homeNotificationCloseTooltip,
                  onPressed: _advance,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
