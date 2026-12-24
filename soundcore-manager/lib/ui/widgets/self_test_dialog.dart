import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../audio/audio_profile.dart';
import '../../audio/live_level_meter.dart';
import '../../l10n/app_l10n.dart';
import '../../state/recorder_controller.dart';
import '../../state/self_test.dart';
import '../../theme/app_tokens.dart';
import 'live_level_bars.dart';

/// Opens the local 「试音自检」 modal.
///
/// The route is Dart-only: no native channel, no `MenuBarSnapshot` key.
Future<void> showSelfTestDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const SelfTestDialog(),
  );
}

/// 「试音自检」: start an ordinary 3 s take and read the device's input level.
///
/// Deliberately never watches the controller: the phase and the level come
/// from the two narrow notifiers, so neither a 10 Hz level window nor a phase
/// change rebuilds the settings page or any `context.watch` subtree.
class SelfTestDialog extends StatefulWidget {
  const SelfTestDialog({super.key});

  @override
  State<SelfTestDialog> createState() => _SelfTestDialogState();
}

class _SelfTestDialogState extends State<SelfTestDialog> {
  /// Local “the user asked to close” flag. It must bypass
  /// `PopScope(canPop: state.running)` for the close button.
  bool _closing = false;

  AudioProfile? _appliedProfile;
  RecorderController? _controller;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final controller = Provider.of<RecorderController>(context, listen: false);
    if (!identical(_controller, controller)) {
      _controller?.selfTestState.removeListener(_onSelfTestState);
      _controller = controller;
      controller.selfTestState.addListener(_onSelfTestState);
    }
  }

  @override
  void dispose() {
    _controller?.selfTestState.removeListener(_onSelfTestState);
    super.dispose();
  }

  void _onSelfTestState() {
    final state = _controller?.selfTestState.value;
    final showsResult =
        state != null &&
        state.phase == SelfTestPhase.done &&
        state.verdict != SelfTestVerdict.none;
    if (!showsResult && _appliedProfile != null && mounted) {
      setState(() => _appliedProfile = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = Provider.of<RecorderController>(context, listen: false);
    return ValueListenableBuilder<SelfTestState>(
      valueListenable: controller.selfTestState,
      builder: (context, state, _) {
        final l = context.l10n;
        return PopScope(
          canPop: !state.running || _closing,
          child: AlertDialog(
            key: const ValueKey('self-test-dialog'),
            scrollable: true,
            title: Text(l.selfTestTitle),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  l.selfTestExplainer,
                  key: const ValueKey('self-test-explainer'),
                  style: TextStyle(
                    color: context.appColors.textSecondary,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  _statusText(l, state),
                  key: const ValueKey('self-test-status'),
                  style: AppType.rowTitle.copyWith(color: context.appColors.textPrimary),
                ),
                const SizedBox(height: AppSpacing.sm),
                LiveLevelBars(
                  key: const ValueKey('self-test-level-bars'),
                  level: controller.liveInputLevel,
                  activeColor: context.appColors.live,
                  idleColor: context.appColors.waveIdle.withValues(
                    alpha: AppOpacity.idleWave,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                ValueListenableBuilder<LiveLevel>(
                  valueListenable: controller.liveInputLevel,
                  builder: (context, level, _) => Text(
                    l.selfTestLevelReadout(
                      level.rmsDb.toStringAsFixed(0),
                      level.peakDb.toStringAsFixed(0),
                    ),
                    key: const ValueKey('self-test-level-readout'),
                    style: AppType.meta.copyWith(color: context.appColors.textMuted),
                  ),
                ),
                if (state.phase == SelfTestPhase.done &&
                    state.verdict != SelfTestVerdict.none) ...[
                  const SizedBox(height: AppSpacing.sm),
                  _resultBlock(l, controller, state),
                ],
              ],
            ),
            actions: [
              TextButton(
                key: const ValueKey('self-test-close'),
                onPressed: () => _close(controller, state),
                child: Text(l.commonClose),
              ),
              TextButton(
                key: const ValueKey('self-test-primary'),
                onPressed: _primaryAction(controller, state),
                child: Text(_primaryLabel(l, state)),
              ),
            ],
          ),
        );
      },
    );
  }

  void _close(RecorderController controller, SelfTestState state) {
    final navigator = Navigator.of(context);
    if (state.running) {
      setState(() => _closing = true);
      unawaited(controller.cancelSelfTest());
      // The rebuilt PopScope has to see `_closing` before the pop, so pop
      // after this frame instead of synchronously.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) navigator.pop();
      });
      return;
    }
    navigator.pop();
  }

  Widget _resultBlock(
    AppLocalizations l,
    RecorderController controller,
    SelfTestState state,
  ) {
    final recommendation = recommendProfileForSelfTest(
      rmsDb: state.maxRmsDb,
      peakDb: state.maxPeakDb,
    );
    return Column(
      key: const ValueKey('self-test-result'),
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          l.selfTestResultReadout(
            state.maxRmsDb.toStringAsFixed(1),
            state.maxPeakDb.toStringAsFixed(1),
          ),
          key: const ValueKey('self-test-result-readout'),
          style: AppType.meta.copyWith(color: context.appColors.textMuted),
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          recommendation == null
              ? l.selfTestNoRecommendation
              : l.selfTestRecommendation(
                  recommendation.label,
                  recommendation.description,
                ),
          key: const ValueKey('self-test-recommendation'),
          style: TextStyle(
            color: context.appColors.textSecondary,
            fontSize: 12,
            height: 1.3,
          ),
        ),
        const SizedBox(height: AppSpacing.xxs),
        Text(
          l.selfTestRecommendationNote,
          key: const ValueKey('self-test-recommendation-note'),
          style: TextStyle(
            color: context.appColors.textMuted,
            fontSize: 11,
            height: 1.3,
          ),
        ),
        if (recommendation != null) ...[
          const SizedBox(height: AppSpacing.xs),
          TextButton(
            key: const ValueKey('self-test-apply-profile'),
            onPressed: () {
              controller.setAudioProfile(recommendation);
              setState(() => _appliedProfile = recommendation);
            },
            child: Text(l.selfTestApplyProfile),
          ),
        ],
        if (_appliedProfile != null) ...[
          const SizedBox(height: AppSpacing.xxs),
          Text(
            l.selfTestAppliedProfile(_appliedProfile!.label),
            key: const ValueKey('self-test-applied'),
            style: TextStyle(
              color: context.appColors.success,
              fontSize: 12,
              height: 1.3,
            ),
          ),
        ],
      ],
    );
  }

  VoidCallback? _primaryAction(
    RecorderController controller,
    SelfTestState state,
  ) {
    switch (state.phase) {
      case SelfTestPhase.stopping:
        return null;
      case SelfTestPhase.starting:
      case SelfTestPhase.waiting:
      case SelfTestPhase.recording:
        return () => unawaited(controller.cancelSelfTest());
      case SelfTestPhase.idle:
      case SelfTestPhase.done:
      case SelfTestPhase.failed:
        return () => unawaited(controller.startSelfTest());
    }
  }

  String _primaryLabel(AppLocalizations l, SelfTestState state) {
    switch (state.phase) {
      case SelfTestPhase.starting:
      case SelfTestPhase.waiting:
      case SelfTestPhase.recording:
        return l.commonCancel;
      case SelfTestPhase.stopping:
        return l.menuBusyPleaseWait;
      case SelfTestPhase.idle:
      case SelfTestPhase.done:
      case SelfTestPhase.failed:
        return l.selfTestStart;
    }
  }

  String _statusText(AppLocalizations l, SelfTestState state) {
    switch (state.phase) {
      case SelfTestPhase.idle:
        return l.selfTestStatusReady;
      case SelfTestPhase.starting:
        return l.statusStartingRecording;
      case SelfTestPhase.waiting:
        return l.selfTestStatusWaiting;
      case SelfTestPhase.recording:
        return l.selfTestStatusMeasuring;
      case SelfTestPhase.stopping:
        return l.selfTestStatusStopping;
      case SelfTestPhase.done:
        return switch (state.verdict) {
          SelfTestVerdict.ok => l.selfTestVerdictOk,
          SelfTestVerdict.tooQuiet => l.selfTestVerdictTooQuiet,
          SelfTestVerdict.clipping => l.selfTestVerdictClipping,
          SelfTestVerdict.none => l.selfTestVerdictCancelled,
        };
      case SelfTestPhase.failed:
        return switch (state.failure) {
          SelfTestFailure.none ||
          SelfTestFailure.error => l.selfTestFailedRetry,
          SelfTestFailure.startRefused => l.selfTestFailedStartRefused,
          SelfTestFailure.startTimeout => l.selfTestFailedStartTimeout,
          SelfTestFailure.noSignal => l.selfTestFailedNoSignal,
          SelfTestFailure.interrupted => l.selfTestFailedInterrupted,
          SelfTestFailure.superseded => l.selfTestFailedSuperseded,
          SelfTestFailure.stopTimeout => l.selfTestFailedStopTimeout,
          SelfTestFailure.disconnected => l.selfTestFailedDisconnected,
        };
    }
  }
}
