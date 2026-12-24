import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../audio/audio_profile.dart';
import '../../l10n/app_l10n.dart';
import '../../platform/app_paths.dart';
import '../../platform/asr_config.dart';
import '../../platform/asr_profile.dart';
import '../../platform/asr_provider_adapter.dart';
import '../../platform/asr_provider_registry.dart';
import '../../platform/asr_secret_bundle.dart';
import '../../platform/asr_service/adapters/openai_adapter.dart';
import '../../platform/asr_service.dart';
import '../../platform/audio_input_service.dart';
import '../../platform/bridge_health.dart';
import '../../platform/bridge_log.dart';
import '../../platform/bridge_service.dart';
import '../../platform/diagnostics_export.dart';
import '../../platform/login_item_service.dart';
import '../../platform/system_notification.dart';
import '../../platform/transcription_engine_service.dart';
import '../../platform/transcription_model_catalog.dart';
import '../../platform/transcription_model_store.dart';
import '../../platform/transcription_provider_catalog.dart';
import '../../platform/wifi_network_service.dart';
import '../../state/app_settings_store.dart';
import '../../state/device_delete_status.dart';
import '../../state/export_catalog.dart';
import '../../state/hotword_store.dart';
import '../../state/recorder_controller.dart';
import '../../theme/app_theme.dart';
import '../../theme/app_tokens.dart';
import '../widgets/adaptive_segmented.dart';
import '../widgets/app_page_scaffold.dart';
import '../widgets/section_group.dart';
import '../widgets/self_test_dialog.dart';
import '../widgets/widgets.dart';
import 'settings_screen/hotwords_dialog.dart';

part 'settings_screen/bridge_diagnostics.dart';
part 'settings_screen/connection_rows.dart';
part 'settings_screen/notifications_startup.dart';
part 'settings_screen/asr_section.dart';
part 'settings_screen/asr_local_models_dialog.dart';
part 'settings_screen/asr_profile_editor_dialog.dart';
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
    this.wifiCapabilityProbe,
    this.pickDiagnosticsDirectory,
    this.exportDiagnosticsBundle,
    this.quarantineDirectory,
    this.openDirectoryPath,
    this.transcriptionModelStore,
    this.transcriptionEngineService,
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

  /// Test seam: full Wi-Fi capability snapshot for the join-mode row.
  ///
  /// Production leaves this null and asks [WifiNetworkService.instance].
  @visibleForTesting
  final Future<WifiNetworkStatus> Function()? wifiCapabilityProbe;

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

  /// Test seam: the model store read and mutated by the local engine group.
  /// Production uses [TranscriptionModelStore.instance].
  @visibleForTesting
  final TranscriptionModelStore? transcriptionModelStore;

  /// Test seam: the engine supervisor behind「立即释放」and the engine status.
  /// Production uses [TranscriptionEngineService.instance].
  @visibleForTesting
  final TranscriptionEngineService? transcriptionEngineService;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<RecorderController, _SettingsScreenSnapshot>(
      selector: (_, c) => _SettingsScreenSnapshot(
        appLocale: c.appLocale,
        autoTransferActive: c.autoTransferActive,
        autoRealtime: c.autoRealtime,
        audioProfile: c.audioProfile,
        autoDeleteDeviceRecordings: c.autoDeleteDeviceRecordings,
        autoGenerateWav: c.autoGenerateWav,
        settingsReady: c.settingsReady,
        autoRestoreDefaultInput: c.autoRestoreDefaultInput,
      ),
      builder: (context, s, _) => _buildScreen(context, l, s),
    );
  }

  Widget _buildScreen(
    BuildContext context,
    AppLocalizations l,
    _SettingsScreenSnapshot s,
  ) {
    final c = context.read<RecorderController>();
    return AppPageScaffold(
      title: l.settingsPageTitle,
      maxContentWidth: _maxContentWidth,
      child: ListView(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.xl,
          AppSpacing.sm,
          AppSpacing.xl,
          AppSpacing.xl,
        ),
        children: [
          SectionLabel(l.settingsSectionGeneral),
          SectionGroup(
            key: const ValueKey('settings-general-group'),
            child: _LanguageRow(
              value: s.appLocale,
              onChanged: c.setAppLocale,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SectionLabel(l.settingsSectionTransfer),
          SectionGroup(
            key: const ValueKey('settings-transfer-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  title: l.settingsAutoTransferTitle,
                  subtitle: s.autoTransferActive
                      ? l.settingsAutoTransferSubtitleActive
                      : l.settingsAutoTransferSubtitleIdle,
                  value: s.autoRealtime,
                  onChanged: c.setAutoRealtime,
                ),
                _AutoJoinSoftApRow(
                  canAutoJoinProbe: canAutoJoinProbe,
                  wifiCapabilityProbe: wifiCapabilityProbe,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SectionLabel(l.settingsSectionAudioProfile),
          SectionGroup(
            key: const ValueKey('settings-audio-profile-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AdaptiveSegmented<AudioProfile>(
                  segments: [
                    for (final profile in AudioProfile.values)
                      ButtonSegment(value: profile, label: Text(profile.label)),
                  ],
                  selected: {s.audioProfile},
                  showSelectedIcon: false,
                  onSelectionChanged: (selection) {
                    if (selection.isNotEmpty) {
                      c.setAudioProfile(selection.first);
                    }
                  },
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  s.audioProfile.description,
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l.settingsAudioProfileNote,
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SectionLabel(l.settingsSectionRetention),
          SectionGroup(
            key: const ValueKey('settings-device-retention-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SettingsSwitch(
                  key: const ValueKey('settings-auto-delete'),
                  title: l.settingsAutoDeleteTitle,
                  subtitle: l.settingsAutoDeleteSubtitle,
                  value: s.autoDeleteDeviceRecordings,
                  onChanged: c.setAutoDeleteDeviceRecordings,
                ),
                const Divider(height: AppSpacing.xxl),
                _SettingsSwitch(
                  key: const ValueKey('settings-auto-wav'),
                  title: l.settingsAutoWavTitle,
                  subtitle: l.settingsAutoWavSubtitle,
                  value: s.autoGenerateWav,
                  onChanged: s.settingsReady ? c.setAutoGenerateWav : null,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SectionLabel(l.settingsSectionAsr),
          SectionGroup(
            key: const ValueKey('settings-asr-group'),
            child: _AsrSection(
              modelStore: transcriptionModelStore,
              engineService: transcriptionEngineService,
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SectionLabel(l.settingsSectionAudioPipeline),
          SectionGroup(
            key: const ValueKey('settings-audio-pipeline-group'),
            child: Column(
              children: [
                // The group already contributes the label→row rhythm; the
                // first InfoRow must not add a second 8 pt top padding or the
                // 音频链路 title-to-first-row ink gap reaches 30 pt.
                InfoRow(
                  label: l.settingsAudioPipelineMicLabel,
                  value: virtualMicDeviceName,
                  padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                ),
                const Divider(),
                InfoRow(
                  label: l.settingsAudioPipelineFormatLabel,
                  value: l.settingsAudioPipelineFormatValue,
                ),
                const Divider(),
                // Live helper health. The app cannot tell "engine running"
                // from "audio reaching soundcore Work", so this renders the
                // helper's own verdict (missing driver / engine failure /
                // readback degraded) instead of a hardcoded placeholder.
                Selector<RecorderController, BridgeHealth>(
                  selector: (_, controller) => controller.bridgeHealth,
                  builder: (_, health, _) => _BridgeStatusRow(health: health),
                ),
                const Divider(),
                InfoRow(
                  label: l.settingsAudioPipelineTargetLabel,
                  value: virtualMicDeviceName,
                ),
                // Default-input detection: the group also states the two
                // identities the user confuses — the Bluetooth device and the
                // virtual microphone — plus the current system default input.
                const Divider(),
                Selector<
                  RecorderController,
                  ({
                    bool connected,
                    bool recording,
                    bool bound,
                    AudioInputStatus status,
                  })
                >(
                  selector: (_, controller) => (
                    connected: controller.connected,
                    recording: controller.recording,
                    bound: controller.bound,
                    status: controller.audioInput,
                  ),
                  builder: (context, input, _) => _AudioInputRows(
                    connected: input.connected,
                    recording: input.recording,
                    bound: input.bound,
                    status: input.status,
                    onFixDefaultInput: context
                        .read<RecorderController>()
                        .fixDefaultInput,
                  ),
                ),
                const Divider(height: AppSpacing.xxl),
                _AutoRestoreGuardSwitch(
                  value: s.autoRestoreDefaultInput,
                  ready: s.settingsReady,
                  onSet: c.setAutoRestoreDefaultInput,
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          SectionLabel(l.settingsSectionDiagnostics),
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
          SectionLabel(l.settingsSectionNotifications),
          const SectionGroup(
            key: ValueKey('settings-notifications-group'),
            child: _NotificationsSection(),
          ),
          const SizedBox(height: AppSpacing.lg),
          // Kept after the read-only diagnostics row: the existing settings
          // groups must all stay above the fold at 720x1600 with 2x text, and
          // this group is the only one that may scroll into view.
          SectionLabel(l.settingsSectionStartup),
          const SectionGroup(
            key: ValueKey('settings-startup-group'),
            child: _StartupSection(),
          ),
        ],
      ),
    );
  }
}

/// The settings-page controller slice.
///
/// Recording progress and live transcript updates notify the controller every
/// ~150 ms, but none of those fields belong here, so this page only rebuilds
/// when a persisted preference it actually renders changes.
class _SettingsScreenSnapshot {
  const _SettingsScreenSnapshot({
    required this.appLocale,
    required this.autoTransferActive,
    required this.autoRealtime,
    required this.audioProfile,
    required this.autoDeleteDeviceRecordings,
    required this.autoGenerateWav,
    required this.settingsReady,
    required this.autoRestoreDefaultInput,
  });

  final AppLocale appLocale;
  final bool autoTransferActive;
  final bool autoRealtime;
  final AudioProfile audioProfile;
  final bool autoDeleteDeviceRecordings;
  final bool autoGenerateWav;
  final bool settingsReady;
  final bool autoRestoreDefaultInput;

  @override
  bool operator ==(Object other) =>
      other is _SettingsScreenSnapshot &&
      other.appLocale == appLocale &&
      other.autoTransferActive == autoTransferActive &&
      other.autoRealtime == autoRealtime &&
      other.audioProfile == audioProfile &&
      other.autoDeleteDeviceRecordings == autoDeleteDeviceRecordings &&
      other.autoGenerateWav == autoGenerateWav &&
      other.settingsReady == settingsReady &&
      other.autoRestoreDefaultInput == autoRestoreDefaultInput;

  @override
  int get hashCode => Object.hash(
    appLocale,
    autoTransferActive,
    autoRealtime,
    audioProfile,
    autoDeleteDeviceRecordings,
    autoGenerateWav,
    settingsReady,
    autoRestoreDefaultInput,
  );
}
