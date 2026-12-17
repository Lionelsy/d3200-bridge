import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../../audio/audio_profile.dart';
import '../../audio/live_level_meter.dart';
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
        return PopScope(
          canPop: !state.running || _closing,
          child: AlertDialog(
            key: const ValueKey('self-test-dialog'),
            scrollable: true,
            title: const Text('试音自检'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '录 3 秒检查设备原始输入的电平，结果会保存为一条本地录音。'
                  '电平不含声场处理：声场只影响虚拟麦克风输出。',
                  key: ValueKey('self-test-explainer'),
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  _statusText(state),
                  key: const ValueKey('self-test-status'),
                  style: AppType.rowTitle,
                ),
                const SizedBox(height: AppSpacing.sm),
                LiveLevelBars(
                  key: const ValueKey('self-test-level-bars'),
                  level: controller.liveInputLevel,
                  activeColor: AppColors.live,
                  idleColor: AppColors.waveIdle.withValues(
                    alpha: AppOpacity.idleWave,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                ValueListenableBuilder<LiveLevel>(
                  valueListenable: controller.liveInputLevel,
                  builder: (context, level, _) => Text(
                    'RMS ${level.rmsDb.toStringAsFixed(0)} dBFS · '
                    '峰值 ${level.peakDb.toStringAsFixed(0)} dBFS',
                    key: const ValueKey('self-test-level-readout'),
                    style: AppType.meta,
                  ),
                ),
                if (state.phase == SelfTestPhase.done &&
                    state.verdict != SelfTestVerdict.none) ...[
                  const SizedBox(height: AppSpacing.sm),
                  _resultBlock(controller, state),
                ],
              ],
            ),
            actions: [
              TextButton(
                key: const ValueKey('self-test-close'),
                onPressed: () => _close(controller, state),
                child: const Text('关闭'),
              ),
              TextButton(
                key: const ValueKey('self-test-primary'),
                onPressed: _primaryAction(controller, state),
                child: Text(_primaryLabel(state)),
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

  Widget _resultBlock(RecorderController controller, SelfTestState state) {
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
          '实测 RMS ${state.maxRmsDb.toStringAsFixed(1)} dBFS · '
          '峰值 ${state.maxPeakDb.toStringAsFixed(1)} dBFS',
          key: const ValueKey('self-test-result-readout'),
          style: AppType.meta,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(
          recommendation == null
              ? '没有明确的声场建议，可按当前声场继续试听。'
              : '参考建议：${recommendation.label}声场：${recommendation.description}',
          key: const ValueKey('self-test-recommendation'),
          style: const TextStyle(
            color: AppColors.textSecondary,
            fontSize: 12,
            height: 1.3,
          ),
        ),
        const SizedBox(height: AppSpacing.xxs),
        const Text(
          '建议按本次实测电平给出，阈值仅作参考，不替代实际听感。',
          key: ValueKey('self-test-recommendation-note'),
          style: TextStyle(
            color: AppColors.textMuted,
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
            child: const Text('切换到推荐声场'),
          ),
        ],
        if (_appliedProfile != null) ...[
          const SizedBox(height: AppSpacing.xxs),
          Text(
            '已切换到「${_appliedProfile!.label}」声场',
            key: const ValueKey('self-test-applied'),
            style: const TextStyle(
              color: AppColors.success,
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

  String _primaryLabel(SelfTestState state) {
    switch (state.phase) {
      case SelfTestPhase.starting:
      case SelfTestPhase.waiting:
      case SelfTestPhase.recording:
        return '取消';
      case SelfTestPhase.stopping:
        return '请稍候';
      case SelfTestPhase.idle:
      case SelfTestPhase.done:
      case SelfTestPhase.failed:
        return '开始试音';
    }
  }

  String _statusText(SelfTestState state) {
    switch (state.phase) {
      case SelfTestPhase.idle:
        return '准备就绪';
      case SelfTestPhase.starting:
        return '正在开始录音…';
      case SelfTestPhase.waiting:
        return '等待设备声音…';
      case SelfTestPhase.recording:
        return '正在测量 3 秒…';
      case SelfTestPhase.stopping:
        return '正在结束试音录音…';
      case SelfTestPhase.done:
        return switch (state.verdict) {
          SelfTestVerdict.ok => '音量正常',
          SelfTestVerdict.tooQuiet => '音量偏小：请靠近麦克风或提高说话音量',
          SelfTestVerdict.clipping => '接近削波：请离远一点或降低音量',
          SelfTestVerdict.none => '试音已取消',
        };
      case SelfTestPhase.failed:
        return switch (state.failure) {
          SelfTestFailure.none || SelfTestFailure.error => '试音失败，请重试',
          SelfTestFailure.startRefused => '未能开始：请确认设备已连接且当前没有录音',
          SelfTestFailure.startTimeout => '等待开始超时，请重试',
          SelfTestFailure.noSignal => '没有收到设备声音：请确认设备正在录音',
          SelfTestFailure.interrupted => '录音被中断，请重试',
          SelfTestFailure.superseded => '试音已被取消',
          SelfTestFailure.stopTimeout => '结束录音超时，请在设备上停止录音',
          SelfTestFailure.disconnected => '设备连接已断开，请重新连接后重试',
        };
    }
  }
}
