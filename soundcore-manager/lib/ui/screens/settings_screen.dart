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
import '../../theme/app_tokens.dart';
import '../widgets/adaptive_segmented.dart';
import '../widgets/app_icons.dart';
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

/// Visual groups on the settings page.
///
/// The page shows one category at a time: wide windows (>= 720 pt) use a
/// lightweight left rail and narrow windows a top capsule bar. Each category
/// owns an independent scroll position.
enum SettingsCategory { general, audioDevice, speech, storageDiagnostics }

/// Recording settings apply to the next recording.
///
/// Visual-spec layout (§6.3): a flat 「偏好设置」 page with a left category
/// rail on wide windows and a top category bar on narrow ones. Preference
/// [SectionGroup]s live inside four categories; the page must never render a
/// standalone 「设置」 (the navigation label owns that word) and never uses
/// [SurfaceCard].
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({
    super.key,
    this.initialCategory = SettingsCategory.general,
    this.bridgeLogFile,
    this.bridgeHealth,
    this.canAutoJoinProbe,
    this.wifiCapabilityProbe,
    this.pickDiagnosticsDirectory,
    this.exportDiagnosticsBundle,
    this.quarantineDirectory,
    this.exportsDirectory,
    this.openDirectoryPath,
    this.transcriptionModelStore,
    this.transcriptionEngineService,
  });

  /// Category shown on first mount. Tests use it to open a specific group
  /// without driving the navigation; production keeps the default.
  final SettingsCategory initialCategory;

  static const double _wideBreakpoint = 720;
  static const double _railWidth = 180;
  static const double _maxContentWidth = 660;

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

  /// Test seam for resolving the local exports root.
  @visibleForTesting
  final Future<Directory> Function()? exportsDirectory;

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
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late SettingsCategory _category = widget.initialCategory;

  void _selectCategory(SettingsCategory category) {
    if (category == _category) return;
    setState(() => _category = category);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return Selector<RecorderController, _SettingsScreenSnapshot>(
      selector: (_, c) => _SettingsScreenSnapshot(
        appLocale: c.appLocale,
        appThemeMode: c.appThemeMode,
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
    return AppPageScaffold(
      title: l.settingsPageTitle,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= SettingsScreen._wideBreakpoint;
          final content = _CategoryContent(
            key: ValueKey('settings-content-${_category.name}'),
            category: _category,
            snapshot: s,
            bridgeLogFile: widget.bridgeLogFile,
            bridgeHealth: widget.bridgeHealth,
            canAutoJoinProbe: widget.canAutoJoinProbe,
            wifiCapabilityProbe: widget.wifiCapabilityProbe,
            pickDiagnosticsDirectory: widget.pickDiagnosticsDirectory,
            exportDiagnosticsBundle: widget.exportDiagnosticsBundle,
            quarantineDirectory: widget.quarantineDirectory,
            exportsDirectory: widget.exportsDirectory,
            openDirectoryPath: widget.openDirectoryPath,
            transcriptionModelStore: widget.transcriptionModelStore,
            transcriptionEngineService: widget.transcriptionEngineService,
          );
          final animated = _CategoryTransition(
            category: _category,
            child: content,
          );
          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  key: const ValueKey('settings-category-rail'),
                  width: SettingsScreen._railWidth,
                  // Traverse the entire rail before entering the form, even
                  // when the first controls overlap the rail vertically.
                  child: FocusTraversalGroup(
                    child: _CategoryRail(
                      category: _category,
                      onSelected: _selectCategory,
                    ),
                  ),
                ),
                Container(width: 1, color: context.appColors.border),
                Expanded(child: FocusTraversalGroup(child: animated)),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _CategoryBar(
                key: const ValueKey('settings-category-bar'),
                category: _category,
                onSelected: _selectCategory,
              ),
              Container(height: 1, color: context.appColors.border),
              Expanded(child: animated),
            ],
          );
        },
      ),
    );
  }
}

/// 120 ms gentle cross-fade between categories, disabled when the platform
/// asks for reduced motion.
class _CategoryTransition extends StatelessWidget {
  const _CategoryTransition({required this.category, required this.child});

  final SettingsCategory category;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.of(context).disableAnimations;
    final duration = reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 120);
    return AnimatedSwitcher(
      duration: duration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      // Keep the first group on the same baseline when switching between
      // a short category and one that fills the scroll viewport.
      layoutBuilder: (current, outgoing) => Stack(
        alignment: Alignment.topCenter,
        children: [...outgoing, ?current],
      ),
      transitionBuilder: (child, animation) {
        final fade = FadeTransition(opacity: animation, child: child);
        if (reduceMotion) return fade;
        final offset = Tween<Offset>(
          begin: const Offset(0, 0.008),
          end: Offset.zero,
        ).animate(animation);
        return SlideTransition(position: offset, child: fade);
      },
      child: child,
    );
  }
}

({String label, AppGlyph icon}) _categoryMeta(
  SettingsCategory category,
  AppLocalizations l,
) {
  return switch (category) {
    SettingsCategory.general => (
      label: l.settingsCategoryGeneral,
      icon: AppGlyph.tune,
    ),
    SettingsCategory.audioDevice => (
      label: l.settingsCategoryAudioDevice,
      icon: AppGlyph.wave,
    ),
    SettingsCategory.speech => (
      label: l.settingsCategorySpeech,
      icon: AppGlyph.speech,
    ),
    SettingsCategory.storageDiagnostics => (
      label: l.settingsCategoryStorageDiagnostics,
      icon: AppGlyph.folder,
    ),
  };
}

class _CategoryNavItem extends StatelessWidget {
  const _CategoryNavItem({
    required this.category,
    required this.selected,
    required this.onTap,
    this.compact = false,
  });

  final SettingsCategory category;
  final bool selected;
  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final colors = context.appColors;
    final meta = _categoryMeta(category, l);
    final foreground = selected ? colors.accentHover : colors.textSecondary;
    return Material(
      color: selected ? colors.selected : Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: AppRadius.controlBorder,
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('settings-nav-${category.name}'),
        onTap: onTap,
        hoverColor: colors.hover,
        borderRadius: AppRadius.controlBorder,
        child: SizedBox(
          height: AppLayout.navItemHeight,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? AppSpacing.md : AppSpacing.sm,
            ),
            child: Row(
              mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max,
              children: [
                AppIcon(meta.icon, size: 18, color: foreground),
                const SizedBox(width: AppSpacing.sm),
                Flexible(
                  child: Text(
                    meta.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: (selected ? AppType.rowTitle : AppType.body)
                        .copyWith(color: foreground),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CategoryRail extends StatelessWidget {
  const _CategoryRail({required this.category, required this.onSelected});

  final SettingsCategory category;
  final ValueChanged<SettingsCategory> onSelected;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.md,
        AppSpacing.sm,
        AppSpacing.md,
        AppSpacing.xl,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final item in SettingsCategory.values) ...[
            _CategoryNavItem(
              category: item,
              selected: item == category,
              onTap: () => onSelected(item),
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
        ],
      ),
    );
  }
}

class _CategoryBar extends StatelessWidget {
  const _CategoryBar({
    super.key,
    required this.category,
    required this.onSelected,
  });

  final SettingsCategory category;
  final ValueChanged<SettingsCategory> onSelected;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.xs,
        AppSpacing.lg,
        AppSpacing.xs,
      ),
      child: Row(
        children: [
          for (final item in SettingsCategory.values) ...[
            _CategoryNavItem(
              category: item,
              selected: item == category,
              compact: true,
              onTap: () => onSelected(item),
            ),
            if (item != SettingsCategory.values.last)
              const SizedBox(width: AppSpacing.xs),
          ],
        ],
      ),
    );
  }
}

class _CategoryContent extends StatelessWidget {
  const _CategoryContent({
    super.key,
    required this.category,
    required this.snapshot,
    required this.bridgeLogFile,
    required this.bridgeHealth,
    required this.canAutoJoinProbe,
    required this.wifiCapabilityProbe,
    required this.pickDiagnosticsDirectory,
    required this.exportDiagnosticsBundle,
    required this.quarantineDirectory,
    required this.exportsDirectory,
    required this.openDirectoryPath,
    required this.transcriptionModelStore,
    required this.transcriptionEngineService,
  });

  final SettingsCategory category;
  final _SettingsScreenSnapshot snapshot;
  final File? bridgeLogFile;
  final ValueListenable<BridgeHealth>? bridgeHealth;
  final Future<bool> Function()? canAutoJoinProbe;
  final Future<WifiNetworkStatus> Function()? wifiCapabilityProbe;
  final Future<String?> Function()? pickDiagnosticsDirectory;
  final Future<DiagnosticsExportResult> Function(String destinationPath)?
  exportDiagnosticsBundle;
  final Future<Directory> Function()? quarantineDirectory;
  final Future<Directory> Function()? exportsDirectory;
  final Future<bool> Function(String path)? openDirectoryPath;
  final TranscriptionModelStore? transcriptionModelStore;
  final TranscriptionEngineService? transcriptionEngineService;

  List<Widget> _children(BuildContext context, AppLocalizations l) {
    final s = snapshot;
    final c = context.read<RecorderController>();
    switch (category) {
      case SettingsCategory.general:
        return [
          SectionLabel(l.settingsSectionGeneral),
          SectionGroup(
            key: const ValueKey('settings-general-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ThemeRow(value: s.appThemeMode, onChanged: c.setThemeMode),
                const Divider(height: AppSpacing.xxl),
                _LanguageRow(value: s.appLocale, onChanged: c.setAppLocale),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.sectionGap),
          SectionLabel(l.settingsSectionStartup),
          const SectionGroup(
            key: ValueKey('settings-startup-group'),
            child: _StartupSection(),
          ),
          const SizedBox(height: AppSpacing.sectionGap),
          SectionLabel(l.settingsSectionNotifications),
          const SectionGroup(
            key: ValueKey('settings-notifications-group'),
            child: _NotificationsSection(),
          ),
        ];
      case SettingsCategory.audioDevice:
        return [
          SectionLabel(l.settingsSectionAudioProfile),
          SectionGroup(
            key: const ValueKey('settings-audio-profile-group'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AdaptiveSegmented<AudioProfile>(
                  widthMode: SegmentWidth.fill,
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
                  style: AppType.body.copyWith(
                    color: context.appColors.textSecondary,
                  ),
                ),
                const SizedBox(height: AppSpacing.xs),
                Text(
                  l.settingsAudioProfileNote,
                  style: AppType.secondary.copyWith(
                    color: context.appColors.textSecondary,
                  ),
                ),
                const Divider(height: AppSpacing.xxl),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Text(
                        l.selfTestExplainer,
                        style: AppType.secondary.copyWith(
                          color: context.appColors.textSecondary,
                        ),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    TextButton(
                      key: const ValueKey('settings-self-test'),
                      style: _rowActionStyle,
                      onPressed: () => showSelfTestDialog(context),
                      child: Text(l.selfTestTitle),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: AppSpacing.sectionGap),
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
          const SizedBox(height: AppSpacing.sectionGap),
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
        ];
      case SettingsCategory.speech:
        return [
          SectionLabel(l.settingsSectionAsr),
          SectionGroup(
            key: const ValueKey('settings-asr-group'),
            child: _AsrSection(
              modelStore: transcriptionModelStore,
              engineService: transcriptionEngineService,
            ),
          ),
        ];
      case SettingsCategory.storageDiagnostics:
        return [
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
          const SizedBox(height: AppSpacing.sectionGap),
          SectionLabel(l.settingsSectionStorage),
          SectionGroup(
            key: const ValueKey('settings-storage-group'),
            child: _StorageLocationsSection(
              exportsDirectory: exportsDirectory,
              quarantineDirectory: quarantineDirectory,
              openDirectoryPath: openDirectoryPath,
            ),
          ),
          const SizedBox(height: AppSpacing.sectionGap),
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
                ),
              ],
            ),
          ),
        ];
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SingleChildScrollView(
      key: PageStorageKey<String>('settings-scroll-${category.name}'),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.xl,
        AppSpacing.sm,
        AppSpacing.xl,
        AppSpacing.xl,
      ),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            maxWidth: SettingsScreen._maxContentWidth,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: _children(context, l),
          ),
        ),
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
    required this.appThemeMode,
    required this.autoTransferActive,
    required this.autoRealtime,
    required this.audioProfile,
    required this.autoDeleteDeviceRecordings,
    required this.autoGenerateWav,
    required this.settingsReady,
    required this.autoRestoreDefaultInput,
  });

  final AppLocale appLocale;
  final AppThemeMode appThemeMode;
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
      other.appThemeMode == appThemeMode &&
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
    appThemeMode,
    autoTransferActive,
    autoRealtime,
    audioProfile,
    autoDeleteDeviceRecordings,
    autoGenerateWav,
    settingsReady,
    autoRestoreDefaultInput,
  );
}
