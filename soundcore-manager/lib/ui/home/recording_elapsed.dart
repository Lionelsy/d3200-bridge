import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../l10n/app_l10n.dart';
import '../../platform/main_window_visibility.dart';
import '../../state/recorder_controller.dart';
import '../recording_presentation.dart';

/// Activity-bar label with a leaf-local 1 Hz clock for App-started takes.
///
/// The shell parent rebuilds on controller notifications (as often as every
/// 150 ms while live). This leaf owns its own clock so those rebuilds never
/// reset the timer or refresh the visible time early: the text only advances
/// on the leaf's own one-second ticks. The clock exists only while the take is
/// live with a known start time and the bar is visible; otherwise the clock is
/// cancelled immediately. Ticking only calls `setState` on this leaf.
class RecordingBarLabel extends StatefulWidget {
  const RecordingBarLabel({
    super.key,
    required this.controller,
    required this.state,
  });

  final RecorderController controller;
  final RecordingTakeState state;

  @override
  State<RecordingBarLabel> createState() => _RecordingBarLabelState();
}

class _RecordingBarLabelState extends State<RecordingBarLabel>
    with WidgetsBindingObserver {
  Duration? _elapsed;
  Timer? _timer;
  late final MainWindowVisibility _windowVisibility;
  bool? _nativeVisible;
  bool _lifecycleVisible = true;

  static bool _isVisible(AppLifecycleState? state) {
    if (state == null) return true;
    return state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
  }

  bool get _windowVisible => _lifecycleVisible && _nativeVisible != false;

  @override
  void initState() {
    super.initState();
    _lifecycleVisible = _isVisible(WidgetsBinding.instance.lifecycleState);
    _windowVisibility = MainWindowVisibility.instance;
    _windowVisibility.attach();
    _nativeVisible = _windowVisibility.visibility.value;
    _windowVisibility.visibility.addListener(_onNativeVisibilityChanged);
    WidgetsBinding.instance.addObserver(this);
    unawaited(_readInitialVisibility());
  }

  Future<void> _readInitialVisibility() async {
    final value = await _windowVisibility.read();
    if (!mounted || value == null) return;
    _applyNativeVisibility(value);
  }

  void _onNativeVisibilityChanged() {
    _applyNativeVisibility(_windowVisibility.visibility.value);
  }

  void _applyNativeVisibility(bool? value) {
    if (!mounted) return;
    final wasVisible = _windowVisible;
    _nativeVisible = value;
    if (wasVisible != _windowVisible) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible = _windowVisible;
    _lifecycleVisible = _isVisible(state);
    if (wasVisible != _windowVisible && mounted) setState(() {});
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _windowVisibility.visibility.removeListener(_onNativeVisibilityChanged);
    _windowVisibility.detach();
    _timer?.cancel();
    _timer = null;
    super.dispose();
  }

  void _syncClock(bool running, {required bool live}) {
    if (running) {
      // A parent rebuild must never restart an already-running clock.
      if (_timer != null) return;
      _elapsed = widget.controller.activeTakeElapsed;
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() {
          _elapsed = widget.controller.activeTakeElapsed;
        });
      });
    } else {
      _timer?.cancel();
      _timer = null;
      // Hiding the bar/window pauses the clock but keeps the last displayed
      // time so the label does not flicker back to the plain copy; leaving the
      // live take clears it.
      if (!live) _elapsed = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final elapsed = widget.controller.activeTakeElapsed;
    final live = widget.state == RecordingTakeState.live && elapsed != null;
    final running = live && Visibility.of(context) && _windowVisible;
    _syncClock(running, live: live);
    final cached = _elapsed;
    final text = live && cached != null
        ? l.homeRecordingElapsedOpen(formatRecordedDuration(cached))
        : activeRecordingBarLabel(widget.state, l10n: l);
    return Text(
      text,
      key: const ValueKey('active-recording-bar-label'),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }
}
