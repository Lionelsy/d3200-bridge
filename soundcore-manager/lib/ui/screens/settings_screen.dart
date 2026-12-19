import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';

import '../../audio/audio_profile.dart';
import '../../platform/app_paths.dart';
import '../../platform/asr_config.dart';
import '../../platform/asr_service.dart';
import '../../platform/asr_transport.dart';
import '../../platform/audio_input_service.dart';
import '../../platform/bridge_health.dart';
import '../../platform/bridge_log.dart';
import '../../platform/bridge_service.dart';
import '../../platform/diagnostics_export.dart';
import '../../platform/login_item_service.dart';
import '../../platform/system_notification.dart';
import '../../platform/transcription_presets.dart';
import '../../platform/wifi_network_service.dart';
import '../../state/app_settings_store.dart';
import '../../state/device_delete_status.dart';
import '../../state/export_catalog.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/section_group.dart';
import '../widgets/self_test_dialog.dart';
import '../widgets/widgets.dart';

part 'settings_screen/bridge_diagnostics.dart';
part 'settings_screen/connection_rows.dart';
part 'settings_screen/notifications_startup.dart';
part 'settings_screen/asr_section.dart';
part 'settings_screen/settings_common.dart';

/// Recording settings apply to the next recording.
///
/// Visual-spec layout (§6.3): a flat 「偏好设置」 page, max content 680.
/// Preference [SectionGroup]s plus a diagnostics group for the bridge log.
/// The page must never render a standalone 「设置」 (the navigation label owns
/// that word) and never uses [SurfaceCard].
class SettingsScreen extends StatelessWidget {
  const SettingsScreen({
    super.key,
    this.bridgeLogFile,
    this.bridgeHealth,
    this.canAutoJoinProbe,
    this.pickDiagnosticsDirectory,
    this.exportDiagnosticsBundle,
    this.quarantineDirectory,
    this.openDirectoryPath,
  });

  static const double _maxContentWidth = 680;

  /// Test seam: the log file the 诊断 row reads.
  ///
  /// Production leaves this null and the row reads the bridge service's
  /// per-user log. A widget test points it at an isolated temporary file
  /// instead of touching the developer's real log.
  @visibleForTesting
  final File? bridgeLogFile;

  /// Test seam: the health signal that refreshes the log row.
  ///
  /// Production leaves this null and the row follows the bridge service's
  /// notifier; a test owns the value so the「log appears later」edge can be
  /// staged deterministically.
  @visibleForTesting
  final ValueListenable<BridgeHealth>? bridgeHealth;

  /// Test seam: whether this Mac may join the device hotspot automatically.
  ///
  /// Production leaves this null and asks [WifiNetworkService.instance].
  @visibleForTesting
  final Future<bool> Function()? canAutoJoinProbe;

  /// Test seam for the diagnostics bundle's destination picker.
  @visibleForTesting
  final Future<String?> Function()? pickDiagnosticsDirectory;

  /// Test seam for writing the diagnostics bundle.
  @visibleForTesting
  final Future<DiagnosticsExportResult> Function(String destinationPath)?
  exportDiagnosticsBundle;

  /// Test seam for resolving the quarantine directory under the exports root.
  @visibleForTesting
  final Future<Directory> Function()? quarantineDirectory;

  /// Test seam for opening a directory in the system file manager.
  @visibleForTesting
  final Future<bool> Function(String path)? openDirectoryPath;

  @override
  Widget build(BuildContext context) {
    final c = context.watch<RecorderController>();

    return AppPageScaffold(
      title: '偏好设置',
      maxContentWidth: _maxContentWidth,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          AppSpacing.sm,
          AppSpacing.xl,
          AppSpacing.xl,
        ),
        children: [
          const SectionLabel('传输'),
          SectionGroup(
            key: const ValueKey('settings-transfer-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  title: '自动传输',
                  subtitle: c.autoTransferActive
                      ? '正在传输设备端未导出录音…'
                      : '自动下载设备上的历史录音',
                  value: c.autoRealtime,
                  onChanged: c.setAutoRealtime,
                ),
                _AutoJoinSoftApRow(canAutoJoinProbe: canAutoJoinProbe),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('录音声场'),
          SectionGroup(
            key: const ValueKey('settings-audio-profile-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SegmentedButton<AudioProfile>(
                  segments: [
                    for (final profile in AudioProfile.values)
                      ButtonSegment(value: profile, label: Text(profile.label)),
                  ],
                  selected: {c.audioProfile},
                  showSelectedIcon: false,
                  onSelectionChanged: (selection) {
                    if (selection.isNotEmpty) {
                      c.setAudioProfile(selection.first);
                    }
                  },
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  c.audioProfile.description,
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                const Text(
                  '只影响虚拟麦克风输出，不改变设备内的原始录音。',
                  style: TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('录音保留'),
          SectionGroup(
            key: const ValueKey('settings-device-retention-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  key: const ValueKey('settings-auto-delete'),
                  title: '用完删除设备录音',
                  subtitle:
                      '作为麦克风录完后，仅当本 App 开始并正常结束、且 Mac 本地副本完整校验'
                      '通过时，才删除设备内的本次录音。设备按键开始、暂停过或断连过的录音保留；'
                      'Mac 副本和文字稿保留。该开关默认开启。',
                  value: c.autoDeleteDeviceRecordings,
                  onChanged: c.setAutoDeleteDeviceRecordings,
                ),
                const Divider(height: AppSpacing.xxl),
                _SettingsSwitch(
                  key: const ValueKey('settings-auto-wav'),
                  title: '同时保留 WAV 副本',
                  subtitle:
                      '默认关闭：录音只保留原始 .opus；播放与分享按需生成 .ogg，转写由 ASR 服务'
                      '处理。开启后新录音额外生成 48 kHz WAV（约 5.76 MB/分钟）。历史 WAV 仍可在'
                      '「清理 WAV 副本」中删除。',
                  value: c.autoGenerateWav,
                  onChanged: c.settingsReady ? c.setAutoGenerateWav : null,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('实时转写'),
          const SectionGroup(
            key: ValueKey('settings-asr-group'),
            child: _AsrSection(),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('音频链路'),
          SectionGroup(
            key: const ValueKey('settings-audio-pipeline-group'),
            child: Column(
              children: [
                // The group already contributes the label→row rhythm; the
                // first InfoRow must not add a second 8 pt top padding or the
                // 音频链路 title-to-first-row ink gap reaches 30 pt.
                const InfoRow(
                  label: '虚拟麦克风',
                  value: virtualMicDeviceName,
                  padding: EdgeInsets.only(bottom: AppSpacing.sm),
                ),
                const Divider(),
                const InfoRow(label: '格式', value: '48 kHz / PCM16 / 单声道'),
                const Divider(),
                // Live helper health. The app cannot tell "engine running"
                // from "audio reaching soundcore Work", so this renders the
                // helper's own verdict (missing driver / engine failure /
                // readback degraded) instead of a hardcoded placeholder.
                Consumer<RecorderController>(
                  builder: (_, controller, _) =>
                      _BridgeStatusRow(health: controller.bridgeHealth),
                ),
                const Divider(),
                const InfoRow(label: '目标设备', value: virtualMicDeviceName),
                // Default-input detection: the group also states the two
                // identities the user confuses — the Bluetooth device and the
                // virtual microphone — plus the current system default input.
                const Divider(),
                Consumer<RecorderController>(
                  builder: (_, controller, _) => _AudioInputRows(
                    connected: controller.connected,
                    recording: controller.recording,
                    bound: controller.bound,
                    status: controller.audioInput,
                    onFixDefaultInput: controller.fixDefaultInput,
                  ),
                ),
                const Divider(height: AppSpacing.xxl),
                _AutoRestoreGuardSwitch(
                  value: c.autoRestoreDefaultInput,
                  ready: c.settingsReady,
                  onSet: c.setAutoRestoreDefaultInput,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('诊断'),
          SectionGroup(
            key: const ValueKey('settings-diagnostics-group'),
            child: Column(
              // Stretch keeps `_BridgeLogRow`'s width constraint (and with it
              // the copy/open right edge) exactly as it was before the entry
              // below was added.
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _BridgeLogRow(logFile: bridgeLogFile, health: bridgeHealth),
                const _DiagnosticsDivider(),
                const _MonitorSleepRow(),
                const _DiagnosticsDivider(),
                _DiagnosticsActions(
                  pickDiagnosticsDirectory: pickDiagnosticsDirectory,
                  exportDiagnosticsBundle: exportDiagnosticsBundle,
                  quarantineDirectory: quarantineDirectory,
                  openDirectoryPath: openDirectoryPath,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          const SectionLabel('提醒'),
          const SectionGroup(
            key: ValueKey('settings-notifications-group'),
            child: _NotificationsSection(),
          ),
          const SizedBox(height: AppSpacing.lg),
          // Kept after the read-only diagnostics row: the existing settings
          // groups must all stay above the fold at 720x1600 with 2x text, and
          // this group is the only one that may scroll into view.
          const SectionLabel('启动与窗口'),
          const SectionGroup(
            key: ValueKey('settings-startup-group'),
            child: _StartupSection(),
          ),
        ],
      ),
    );
  }
}
