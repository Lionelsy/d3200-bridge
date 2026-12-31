import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// English copy length budgets and hygiene checks for the ARB catalogs.
///
/// Each tight layout slot has a maximum length in Unicode scalar values
/// (runes), derived from the English layout review: a 13 pt SF Pro glyph is
/// about 7 px wide, so a 22-rune row title fits the 264 pt popover row, a
/// 9-rune chip fits four sound-field chips side by side, and so on.
///
/// Keys are classified by an explicit table first because a key's domain
/// prefix does not tell whether its copy sits in a tight slot. Unlisted keys
/// fall back by domain prefix:
///   * `menu*` -> statusMenuTitle (40 runes)
///   * `nav*` -> navLabel (9 runes)
///   * `notice*Title` -> alertTitle (60 runes)
///   * `notice*Body` -> alertBody (160 runes)
///   * `asrConfigMode*` -> segmented3 (9 runes)
///   * `asrConfigProtocol*` -> segmented2 (18 runes)
///   * everything else -> prose (600 runes)
///
/// `prose` is only a sanity ceiling for long body copy (the current longest
/// English value is 520 runes); it does not protect a tight slot. Every new
/// key that renders in a tight slot must be added to [_slotFor] below, and
/// every intentional budget exception must be added to [_overrideCaps] with
/// a reason.

// Slot names used by [_slotCaps] and [_slotFor].
const String _slotPopoverRowTitle = 'popoverRowTitle';
const String _slotPopoverProfileChip = 'popoverProfileChip';
const String _slotPopoverHeaderState = 'popoverHeaderState';
const String _slotPopoverHeaderDetail = 'popoverHeaderDetail';
const String _slotStatusMenuTitle = 'statusMenuTitle';
const String _slotNavLabel = 'navLabel';
const String _slotWorkbenchTitle = 'workbenchTitle';
const String _slotStatusPill = 'statusPill';
const String _slotNarrowGridButton = 'narrowGridButton';
const String _slotSegmented3 = 'segmented3';
const String _slotSegmented2 = 'segmented2';
const String _slotSettingsRowTitle = 'settingsRowTitle';
const String _slotSettingsRowSubtitle = 'settingsRowSubtitle';
const String _slotAlertTitle = 'alertTitle';
const String _slotAlertBody = 'alertBody';
const String _slotAsrBadge = 'asrBadge';
const String _slotLocalActionButton = 'localActionButton';
const String _slotLocalModelMeta = 'localModelMeta';
const String _slotProse = 'prose';

/// Maximum rune count per layout slot.
const Map<String, int> _slotCaps = <String, int>{
  _slotPopoverRowTitle: 22,
  _slotPopoverProfileChip: 9,
  _slotPopoverHeaderState: 16,
  _slotPopoverHeaderDetail: 34,
  _slotStatusMenuTitle: 40,
  _slotNavLabel: 9,
  _slotWorkbenchTitle: 18,
  _slotStatusPill: 16,
  _slotNarrowGridButton: 12,
  _slotSegmented3: 9,
  _slotSegmented2: 18,
  _slotSettingsRowTitle: 26,
  _slotSettingsRowSubtitle: 110,
  _slotAlertTitle: 60,
  _slotAlertBody: 160,
  _slotAsrBadge: 24,
  _slotLocalActionButton: 14,
  _slotLocalModelMeta: 60,
  _slotProse: 600,
};

/// Explicit key-to-slot classification for every tight-slot key that is not
/// already covered by its domain prefix.
const Map<String, String> _slotFor = <String, String>{
  // Popover action rows and captions (22 runes). Shared with the device
  // screen's narrow recording controls; those buttons ellipsize and carry a
  // full tooltip, so the 22-rune row-title budget also bounds them.
  'menuStartRecording': _slotPopoverRowTitle,
  'menuPauseRecording': _slotPopoverRowTitle,
  'menuResumeRecording': _slotPopoverRowTitle,
  'menuStopRecording': _slotPopoverRowTitle,
  'menuCancelQueuedStart': _slotPopoverRowTitle,
  'menuDisconnectDevice': _slotPopoverRowTitle,
  'menuBindDevice': _slotPopoverRowTitle,
  'menuUnbindDevice': _slotPopoverRowTitle,
  'menuConnectDevice': _slotPopoverRowTitle,
  'menuConnectNamed': _slotPopoverRowTitle,
  'menuScanNearby': _slotPopoverRowTitle,
  'menuStopScan': _slotPopoverRowTitle,
  'menuShowMainWindow': _slotPopoverRowTitle,
  'menuOpenWorkbench': _slotPopoverRowTitle,
  'menuMore': _slotPopoverRowTitle,
  'menuBusyPleaseWait': _slotPopoverRowTitle,
  'menuSetDefaultInput': _slotPopoverRowTitle,
  'menuDefaultInput': _slotPopoverRowTitle,
  'menuDefaultInputIsDefault': _slotPopoverRowTitle,
  'menuDefaultInputNotDefault': _slotPopoverRowTitle,
  'menuDefaultInputUnknown': _slotPopoverRowTitle,
  'menuAudioProfileMenuTitle': _slotPopoverRowTitle,
  'menuSoundFieldLabel': _slotPopoverRowTitle,
  'menuRecentAlerts': _slotPopoverRowTitle,
  'menuUnbind': _slotPopoverRowTitle,

  // The four sound-field chips also label the audio-profile segmented
  // control, so the chip budget bounds both uses.
  'menuProfileFar': _slotPopoverProfileChip,
  'menuProfileShirt': _slotPopoverProfileChip,
  'menuProfileClose': _slotPopoverProfileChip,
  'menuProfileOff': _slotPopoverProfileChip,

  // First line of the popover header (state column, 16 runes alongside the
  // trailing status detail).
  'menuStateConnecting': _slotPopoverHeaderState,
  'menuStateTakeUnknown': _slotPopoverHeaderState,
  // Hero note title; alternates with menuStateTakeUnknown in one 16-rune line.
  'detailDeviceTakeTitle': _slotPopoverHeaderState,
  'menuStateDisconnected': _slotPopoverHeaderState,
  'menuStateConnected': _slotPopoverHeaderState,
  'statusRecording': _slotPopoverHeaderState,
  'commonPaused': _slotPopoverHeaderState,
  'snapshotStateSavingPrevious': _slotPopoverHeaderState,
  'deviceScanning': _slotPopoverHeaderState,

  // Second line of the popover header (status detail, 34 runes). These are
  // the status texts the menu-bar snapshot can place beside the state.
  'homeQueuedStartPending': _slotPopoverHeaderDetail,
  'snapshotStatusReceivingAudio': _slotPopoverHeaderDetail,
  'snapshotStatusRecordedElapsed': _slotPopoverHeaderDetail,
  'snapshotStatusPausedKept': _slotPopoverHeaderDetail,
  // Popover header detail line (34 runes): device-button take status.
  'snapshotStatusDeviceButtonTake': _slotPopoverHeaderDetail,
  // Popover header detail line (34 runes): paused device-button take status.
  'snapshotStatusDeviceButtonTakePaused': _slotPopoverHeaderDetail,
  // Popover header detail line (34 runes): unproven read-only take status.
  'snapshotStatusTakeUnconfirmed': _slotPopoverHeaderDetail,
  'wifiSheetTitleTransferring': _slotPopoverHeaderDetail,
  'wifiSheetSwitchToManual': _slotPopoverRowTitle,
  'wifiSheetRetryLeave': _slotPopoverRowTitle,
  'wifiSheetRetryAutoJoin': _slotPopoverRowTitle,
  'snapshotBusyDownloading': _slotPopoverHeaderDetail,
  'snapshotBusyDeleting': _slotPopoverHeaderDetail,
  'snapshotBusySyncing': _slotPopoverHeaderDetail,
  'snapshotBusySaving': _slotPopoverHeaderDetail,
  'snapshotBusyWorking': _slotPopoverHeaderDetail,

  // Workbench header title (18 runes at the 320 pt split width).
  'homeWorkbenchTitle': _slotWorkbenchTitle,

  // Inline status pills (16 runes). `menuStateConnected` and
  // `deviceRecordingActive` are listed under their tighter header/button
  // slots above; both caps are stricter than or equal to the pill budget.
  'commonRecordingTitle': _slotStatusPill,
  'commonSaving': _slotStatusPill,
  'deviceBound': _slotStatusPill,
  'deviceBoundOnDevice': _slotStatusPill,
  'scanConnectingPill': _slotStatusPill,
  'scanStatusBound': _slotStatusPill,
  'scanStatusUnpaired': _slotStatusPill,
  'scanStatusBoundElsewhere': _slotStatusPill,

  // Device-page narrow grid buttons (12 runes; about 130 pt each in the
  // 2x2 grid). The shared recording buttons above are bounded by 22 runes.
  'deviceSyncClock': _slotNarrowGridButton,
  'deviceRecordingActive': _slotNarrowGridButton,
  'commonResume': _slotNarrowGridButton,
  'detailPause': _slotNarrowGridButton,

  // Core segmented controls: ASR mode has three segments (9 runes each);
  // the protocol control and the detail original/translation toggle have
  // two wider segments (18 runes each).
  'asrConfigModeAuto': _slotSegmented3,
  'asrConfigModeStream': _slotSegmented3,
  'asrConfigModeBatch': _slotSegmented3,
  'asrConfigProtocolOpenAi': _slotSegmented2,
  'asrConfigProtocolInference': _slotSegmented2,
  'detailOriginalLabel': _slotSegmented2,
  'detailTranslationLabel': _slotSegmented2,
  'settingsWifiJoinModeAuto': _slotSegmented2,
  'settingsWifiJoinModeManual': _slotSegmented2,

  // Settings row titles (26 runes) and subtitles (110 runes). Rows can wrap;
  // these ceilings keep a single row from growing into a paragraph.
  'settingsLanguageTitle': _slotSettingsRowTitle,
  'settingsAutoTransferTitle': _slotSettingsRowTitle,
  'settingsAutoDeleteTitle': _slotSettingsRowTitle,
  'settingsAutoWavTitle': _slotSettingsRowTitle,
  'settingsWifiJoinModeTitle': _slotSettingsRowTitle,
  'connectionAutoRestoreGuardTitle': _slotSettingsRowTitle,
  'notifyMasterTitle': _slotSettingsRowTitle,
  'notifyRecordingInterruptedTitle': _slotSettingsRowTitle,
  'notifyLowBatteryTitle': _slotSettingsRowTitle,
  'notifyBridgeUnhealthyTitle': _slotSettingsRowTitle,
  'notifyTranscriptionDoneTitle': _slotSettingsRowTitle,
  'notifyInputGuardPausedTitle': _slotSettingsRowTitle,
  'notifyAlertSoundTitle': _slotSettingsRowTitle,
  'startupLaunchAtLoginTitle': _slotSettingsRowTitle,
  'startupSilentStartTitle': _slotSettingsRowTitle,
  'startupHideOnCloseTitle': _slotSettingsRowTitle,
  'bridgeLogTitle': _slotSettingsRowTitle,
  'bridgeMonitorIdleSleepTitle': _slotSettingsRowTitle,
  'settingsLocalStorageTitle': _slotSettingsRowTitle,
  'settingsDeviceCleanupTitle': _slotSettingsRowTitle,
  'settingsDiagnosticsBundleTitle': _slotSettingsRowTitle,
  'settingsOpenExportsAction': _slotSettingsRowTitle,
  'settingsOpenQuarantineAction': _slotSettingsRowTitle,
  'settingsDeviceCleanupAction': _slotSettingsRowTitle,
  'bridgeLogCopyTail': _slotSettingsRowTitle,
  'bridgeLogOpen': _slotSettingsRowTitle,
  'settingsDiagnosticsExportAction': _slotSettingsRowTitle,
  'asrSettingsSwitchTitle': _slotSettingsRowTitle,
  'settingsLanguageSubtitle': _slotSettingsRowSubtitle,
  'settingsAutoTransferSubtitleActive': _slotSettingsRowSubtitle,
  'settingsAutoTransferSubtitleIdle': _slotSettingsRowSubtitle,
  'settingsAutoDeleteSubtitle': _slotSettingsRowSubtitle,
  'settingsAutoWavSubtitle': _slotSettingsRowSubtitle,
  'settingsWifiCapabilityNamed': _slotSettingsRowSubtitle,
  'settingsWifiCapabilityUnnamed': _slotSettingsRowSubtitle,
  'settingsWifiCapabilityNotAssociated': _slotSettingsRowSubtitle,
  'settingsWifiCapabilityOff': _slotSettingsRowSubtitle,
  'settingsWifiCapabilityUnknown': _slotSettingsRowSubtitle,
  'connectionAutoRestoreGuardSubtitle': _slotSettingsRowSubtitle,
  'notifyMasterSubtitle': _slotSettingsRowSubtitle,
  'notifyRecordingInterruptedSubtitle': _slotSettingsRowSubtitle,
  'notifyLowBatterySubtitle': _slotSettingsRowSubtitle,
  'notifyBridgeUnhealthySubtitle': _slotSettingsRowSubtitle,
  'notifyTranscriptionDoneSubtitle': _slotSettingsRowSubtitle,
  'notifyInputGuardPausedSubtitle': _slotSettingsRowSubtitle,
  'notifyAlertSoundSubtitle': _slotSettingsRowSubtitle,
  'startupLaunchAtLoginSubtitle': _slotSettingsRowSubtitle,
  'startupSilentStartSubtitle': _slotSettingsRowSubtitle,
  'startupHideOnCloseSubtitleOn': _slotSettingsRowSubtitle,
  'startupHideOnCloseSubtitleOff': _slotSettingsRowSubtitle,
  'bridgeLogSubtitleExists': _slotSettingsRowSubtitle,
  'bridgeLogSubtitleMissing': _slotSettingsRowSubtitle,
  'bridgeMonitorIdleSleepSubtitle': _slotSettingsRowSubtitle,
  'settingsLocalStorageSubtitle': _slotSettingsRowSubtitle,
  'settingsDeviceCleanupSubtitle': _slotSettingsRowSubtitle,
  'settingsDiagnosticsBundleSubtitle': _slotSettingsRowSubtitle,
  'asrSettingsSubtitleUnconfigured': _slotSettingsRowSubtitle,
  'asrSettingsSubtitleUnavailable': _slotSettingsRowSubtitle,
  'asrSettingsSubtitleStarting': _slotSettingsRowSubtitle,
  'asrSettingsSubtitleReady': _slotSettingsRowSubtitle,
  'asrSettingsSubtitleFailed': _slotSettingsRowSubtitle,
  'asrSettingsSubtitleStopped': _slotSettingsRowSubtitle,

  // Alert titles and bodies. The `notice*Title` / `notice*Body` prefixes
  // already default to these slots; the home banners and the input-guard
  // alert copy are classified explicitly for completeness.
  'homeAutoDeleteNoticeTitle': _slotAlertTitle,
  'homeDefaultInputNoticeTitle': _slotAlertTitle,
  'inputGuardPausedTitle': _slotAlertTitle,
  // Hero note hint: the live hero slot wraps it up to three lines at 1.0x;
  // narrower slots scale the note down instead of cutting the sentence.
  'detailDeviceTakeHint': _slotAlertTitle,
  'inputGuardPausedBody': _slotAlertBody,
  'asrLocalTranscriptionDoneBody': _slotAlertBody,
  'wifiSheetJoiningHotspot': _slotAlertBody,
  'wifiSheetOneClickNotice': _slotAlertBody,
  'wifiSheetLeavingHotspot': _slotAlertBody,
  'wifiSheetNetworkRestored': _slotAlertBody,
  'wifiSheetNetworkLeftHotspot': _slotAlertBody,
  'wifiSheetNetworkAttention': _slotAlertBody,
  'wifiSheetNetworkAttentionRestore': _slotAlertBody,
  'wifiStartupRecoveryRestoredNotice': _slotAlertBody,
  'wifiStartupRecoveryLeftNotice': _slotAlertBody,
  'wifiProgressAutoJoinAdminRequired': _slotAlertBody,
  'wifiProgressAutoJoinWifiOff': _slotAlertBody,

  // Transcription Hub rows, badges, editor labels and privacy copy.
  'settingsAsrAddProfile': _slotSettingsRowTitle,
  'settingsAsrProfileLabel': _slotSettingsRowTitle,
  'settingsAsrProfileLabelHint': _slotSettingsRowSubtitle,
  'settingsAsrProviderLabel': _slotSettingsRowTitle,
  'settingsAsrProviderOpenAi': _slotSettingsRowTitle,
  'settingsAsrProviderInference': _slotSettingsRowTitle,
  'settingsAsrProviderDoubao': _slotSettingsRowTitle,
  'settingsAsrProviderXfyunIat': _slotSettingsRowTitle,
  'settingsAsrProviderXfyunLfasr': _slotSettingsRowTitle,
  'settingsAsrProviderSiliconflow': _slotSettingsRowTitle,
  'settingsAsrProviderTogether': _slotSettingsRowTitle,
  'settingsAsrProviderMistral': _slotSettingsRowTitle,
  'settingsAsrProviderGroq': _slotSettingsRowTitle,
  'settingsAsrProviderCustom': _slotSettingsRowTitle,
  'settingsAsrProviderXfyunRtasr': _slotSettingsRowTitle,
  'settingsAsrProviderBailian': _slotSettingsRowTitle,
  'settingsAsrEditProfileTitle': _slotSettingsRowTitle,
  'settingsAsrModeOff': _slotSegmented3,
  'settingsAsrModeLocal': _slotSegmented3,
  'settingsAsrModeCloud': _slotSegmented3,
  'settingsAsrOffNote': _slotSettingsRowSubtitle,
  'settingsAsrAutoSubtitle': _slotSettingsRowSubtitle,
  'settingsAsrAutoNoLocalModel': _slotAlertBody,
  'settingsAsrAutoCredentialMissing': _slotAlertBody,
  'settingsAsrUnsupportedProfile': _slotSettingsRowSubtitle,
  'settingsAsrManageModelsTitle': _slotSettingsRowTitle,
  'settingsAsrAdvancedOptions': _slotSettingsRowTitle,
  'settingsAsrAdvancedSettings': _slotSettingsRowTitle,
  'settingsAsrLocalSelectModelHint': _slotSettingsRowSubtitle,
  'settingsAsrLocalDownloadRecommended': _slotProse,
  'settingsAsrLocalSwitchDefault': _slotProse,
  'settingsAsrManageModels': _slotProse,
  'settingsAsrPrivacyShort': _slotSettingsRowSubtitle,
  'settingsAsrProfileEditTooltip': _slotSettingsRowTitle,
  'settingsAsrProfileDeleteTooltip': _slotSettingsRowTitle,
  'settingsAsrProfileTestTooltip': _slotSettingsRowTitle,
  'settingsAsrProfileSelectTooltip': _slotSettingsRowTitle,
  'settingsAsrProfileSelectedTooltip': _slotSettingsRowTitle,
  'settingsAsrSecretKey': _slotSettingsRowTitle,
  'settingsAsrSecretAppId': _slotSettingsRowTitle,
  'settingsAsrSecretApiSecret': _slotSettingsRowTitle,
  'settingsAsrSecretAccessToken': _slotSettingsRowTitle,
  'settingsAsrSecretHint': _slotSettingsRowSubtitle,
  'settingsAsrSecretHintNew': _slotSettingsRowSubtitle,
  'settingsAsrSecretStored': _slotSettingsRowSubtitle,
  'settingsAsrOptionResourceId': _slotSettingsRowTitle,
  'settingsAsrOptionAuthMode': _slotSettingsRowTitle,
  'settingsAsrOptionAuthModeAppKey': _slotSettingsRowTitle,
  'settingsAsrOptionAuthModeSingle': _slotSettingsRowTitle,
  'settingsAsrOptionFileMode': _slotSettingsRowTitle,
  'settingsAsrOptionFileModeAuto': _slotSettingsRowTitle,
  'settingsAsrOptionFileModeIat': _slotSettingsRowTitle,
  'settingsAsrOptionFileModeLfasr': _slotSettingsRowTitle,
  'settingsAsrOptionFieldProfile': _slotSettingsRowTitle,
  'settingsAsrOptionFieldProfileOpenAi': _slotSettingsRowTitle,
  'settingsAsrOptionFieldProfileMinimal': _slotSettingsRowTitle,
  'settingsAsrOptionFieldProfileTogether': _slotSettingsRowTitle,
  'settingsAsrOptionFieldProfileMistral': _slotSettingsRowTitle,
  'settingsAsrOptionNoAuth': _slotSettingsRowTitle,
  'settingsAsrStatusUnverified': _slotAsrBadge,
  'settingsAsrStatusCredentialMissing': _slotAsrBadge,
  'settingsAsrStatusVerified': _slotAsrBadge,
  'settingsAsrStatusNotDownloaded': _slotAsrBadge,
  'settingsAsrDeleteTitle': _slotSettingsRowTitle,
  'settingsAsrDeleteBody': _slotAlertBody,
  'settingsAsrDeleteConfirmAction': _slotSettingsRowTitle,
  'settingsAsrNoProfiles': _slotSettingsRowSubtitle,
  // Local engine group: model card metadata lines and badges.
  'settingsAsrLocalProfileLabel': _slotSettingsRowTitle,
  'settingsAsrLocalEngineStatus': _slotSettingsRowSubtitle,
  'settingsAsrLocalEngineStateStopped': _slotAsrBadge,
  'settingsAsrLocalEngineStateStarting': _slotAsrBadge,
  'settingsAsrLocalEngineStateReady': _slotAsrBadge,
  'settingsAsrLocalEngineStateFailed': _slotAsrBadge,
  'settingsAsrLocalReleaseNow': _slotLocalActionButton,
  'settingsAsrLocalReleaseDone': _slotAlertBody,
  'settingsAsrLocalRecommendedBadge': _slotAsrBadge,
  'settingsAsrLocalCurrentBadge': _slotAsrBadge,
  'settingsAsrLocalTierDefault': _slotAsrBadge,
  'settingsAsrLocalTierFlagship': _slotAsrBadge,
  'settingsAsrLocalTierMultilingual': _slotAsrBadge,
  'settingsAsrLocalModelUpgraded': _slotAlertBody,
  'settingsAsrLocalFilesLine': _slotLocalModelMeta,
  'settingsAsrLocalQuantSizeLine': _slotLocalModelMeta,
  'settingsAsrLocalLicenseLine': _slotLocalModelMeta,
  'settingsAsrLocalMemoryLine': _slotLocalModelMeta,
  'settingsAsrLocalChecksumLine': _slotLocalModelMeta,
  'settingsAsrLocalSourceLine': _slotLocalModelMeta,
  'settingsAsrLocalMirrorLine': _slotLocalModelMeta,
  'settingsAsrLocalStatusDownloading': _slotAsrBadge,
  'settingsAsrLocalStatusVerifying': _slotAsrBadge,
  'settingsAsrLocalStatusReady': _slotAsrBadge,
  'settingsAsrLocalStatusFailed': _slotAsrBadge,
  'settingsAsrLocalActionDownload': _slotLocalActionButton,
  'settingsAsrLocalActionResume': _slotLocalActionButton,
  'settingsAsrLocalActionDelete': _slotLocalActionButton,
  'settingsAsrLocalActionSetActive': _slotLocalActionButton,
  'settingsAsrLocalErrorInvalidModel': _slotAlertBody,
  'settingsAsrLocalErrorInvalidSource': _slotAlertBody,
  'settingsAsrLocalErrorInvalidMirrorUrl': _slotAlertBody,
  'settingsAsrLocalErrorNoSource': _slotAlertBody,
  'settingsAsrLocalErrorDiskCheckFailed': _slotAlertBody,
  'settingsAsrLocalErrorInsufficientDiskSpace': _slotAlertBody,
  'settingsAsrLocalErrorNetwork': _slotAlertBody,
  'settingsAsrLocalErrorIo': _slotAlertBody,
  'settingsAsrLocalErrorHttpStatus': _slotAlertBody,
  'settingsAsrLocalErrorContentLength': _slotAlertBody,
  'settingsAsrLocalErrorSizeMismatch': _slotAlertBody,
  'settingsAsrLocalErrorChecksum': _slotAlertBody,
  'settingsAsrLocalErrorInvalidFile': _slotAlertBody,
  'settingsAsrLocalErrorManifest': _slotAlertBody,
  'settingsAsrLocalErrorProxy': _slotAlertBody,
  'settingsAsrLocalErrorDelete': _slotAlertBody,
  'settingsAsrLocalErrorGeneric': _slotAlertBody,
  'settingsAsrLocalPartialFailedSegment': _slotAlertBody,
  'settingsAsrLocalPartialNotice': _slotAlertBody,
  'settingsAsrLocalMirrorLabel': _slotSettingsRowTitle,
  'settingsAsrLocalMirrorHint': _slotSettingsRowSubtitle,
  'settingsAsrLocalMirrorHelp': _slotAlertBody,
  'settingsAsrLocalDownloadSourceLabel': _slotSettingsRowTitle,
  'settingsAsrLocalDownloadSourceAuto': _slotSettingsRowTitle,
  'settingsAsrLocalDownloadSourceModelScope': _slotSettingsRowTitle,
  'settingsAsrLocalDownloadSourceHuggingFace': _slotSettingsRowTitle,
  'settingsAsrLocalDownloadSourceMirror': _slotSettingsRowTitle,
  'settingsAsrLocalDownloadSourceAutoHint': _slotAlertBody,
  'settingsAsrLocalDownloadSourceSaved': _slotAlertBody,
  'settingsAsrLocalChannelsLine': _slotLocalModelMeta,
  'settingsAsrLocalOfflineModelLabel': _slotSettingsRowTitle,
  'settingsAsrLocalOfflineModelFollow': _slotSettingsRowTitle,
  'settingsAsrLocalOfflineModelHelp': _slotAlertBody,
  'settingsAsrLocalOfflineModelSaved': _slotAlertBody,
  'settingsAsrLocalIdleLabel': _slotSettingsRowTitle,
  'settingsAsrLocalIdleRangeError': _slotAlertBody,
  'settingsAsrLocalContextLabel': _slotSettingsRowTitle,
  'settingsAsrLocalContextHint': _slotSettingsRowSubtitle,
  'settingsAsrLocalContextHelp': _slotAlertBody,
  'settingsAsrLocalSaveSettings': _slotLocalActionButton,
  'settingsAsrLocalSettingsSaved': _slotAlertBody,
  'settingsAsrLocalModelSelected': _slotAlertBody,
  'settingsAsrLocalDeleteTitle': _slotSettingsRowTitle,
  'settingsAsrLocalDeleteBody': _slotAlertBody,
  'settingsAsrLocalDeleteInUseWarning': _slotAlertBody,
  'settingsAsrLocalDeleted': _slotAlertBody,
  'settingsAsrPrivacyPolicyLink': _slotSettingsRowTitle,
  'settingsAsrLocalPrivacyNote': _slotAlertBody,
  'settingsAsrErrorAuth': _slotAlertBody,
  'settingsAsrErrorNotEnabled': _slotAlertBody,
  'settingsAsrErrorQuota': _slotAlertBody,
  'settingsAsrErrorInvalidRequest': _slotAlertBody,
  'settingsAsrErrorNetwork': _slotAlertBody,
  'settingsAsrErrorTimeout': _slotAlertBody,
  'settingsAsrErrorServer': _slotAlertBody,
  'settingsAsrErrorEmptyAudio': _slotAlertBody,
  'settingsAsrErrorUnknown': _slotAlertBody,
  'settingsAsrErrorClockSkew': _slotAlertBody,
  'settingsAsrErrorInvalidAudio': _slotAlertBody,
  'settingsAsrErrorKeepAudio': _slotAlertBody,
  'settingsAsrErrorAudioTooLong': _slotAlertBody,
  'settingsAsrErrorAudioTooShort': _slotAlertBody,
  'settingsAsrErrorIdleTimeout': _slotAlertBody,
  'settingsAsrErrorChunkTooLarge': _slotAlertBody,
  'settingsAsrErrorNotConfigured': _slotAlertBody,
  'settingsAsrErrorLocalModelMissing': _slotAlertBody,
  'settingsAsrErrorLocalEngineUnavailable': _slotAlertBody,
  'settingsAsrErrorLocalEngineStartFailed': _slotAlertBody,
  'settingsAsrErrorLocalTranscriptionIncomplete': _slotAlertBody,
  'settingsAsrFallbackIatNotice': _slotAlertBody,
  'settingsAsrProfileSaved': _slotAlertBody,
  'settingsAsrProfileDeleted': _slotAlertBody,
  'settingsAsrProfileDiscarded': _slotAlertBody,
  'settingsAsrProfileBlockedRetry': _slotSettingsRowTitle,
  'settingsAsrProfileBlockedDiscard': _slotSettingsRowTitle,
  'settingsAsrProfileCredentialMissing': _slotAlertBody,
  'settingsAsrProfileInvalidId': _slotAlertBody,
  'settingsAsrProfileInvalidSecret': _slotAlertBody,
  'settingsAsrProfileNotFound': _slotAlertBody,
  'settingsAsrProfileDeleteFailed': _slotAlertBody,
  'settingsAsrProfileUnsupportedSchema': _slotAlertBody,
  'settingsAsrProfileCorrupt': _slotAlertBody,
  'settingsAsrProfileBlocked': _slotAlertBody,
  'settingsAsrProfileSecretSaveFailed': _slotAlertBody,
  'settingsAsrProfileJournalFailed': _slotAlertBody,
  'settingsAsrProfileTestSuccess': _slotAlertBody,
  'settingsAsrProfileTestFailed': _slotAlertBody,
  'settingsAsrProfileSecretUnconfirmed': _slotAlertBody,
  'settingsAsrErrorFileRealtimeOnly': _slotAlertBody,
  'settingsAsrErrorFileNotSupported': _slotAlertBody,
  'settingsAsrProfileNoPending': _slotAlertBody,
  'settingsAsrProfileBaseUrlRequired': _slotAlertBody,
  'asrHealthFailedNextStep': _slotSettingsRowSubtitle,
  'asrHealthFailedWithNextStep': _slotAlertBody,
  // Offline whole-file transcription workflow entries (detail, local batch,
  // and device context menu).
  'detailEmptyTranscribe': _slotSettingsRowTitle,
  'detailOfflineModelHintLocal': _slotSettingsRowSubtitle,
  'libraryDownloadAndTranscribe': _slotSettingsRowTitle,
  'libraryTranscribeSelected': _slotSettingsRowTitle,
  'libraryBatchTranscribePreparing': _slotSettingsRowSubtitle,
  'libraryBatchTranscribeStopping': _slotSettingsRowSubtitle,
  'libraryBatchTranscribeStoppingCurrentItem': _slotSettingsRowSubtitle,
  'libraryBatchTranscribeDialogTitle': _slotAlertTitle,
  'libraryBatchTranscribeDialogBodyMixed': _slotAlertBody,
  'libraryBatchTranscribeDialogBodyAllExisting': _slotAlertBody,
  'libraryBatchTranscribeMissingOnly': _slotStatusMenuTitle,
  'libraryBatchTranscribeOverwriteAll': _slotStatusMenuTitle,
  'libraryBatchTranscribeStoppedSummary': _slotAlertBody,
  'libraryBatchTranscribeStoppedWithFailure': _slotAlertBody,
  'libraryBatchTranscribedCount': _slotAlertBody,
  'libraryBatchTranscribedSkipped': _slotAlertBody,
  'libraryBatchTranscribedPending': _slotAlertBody,
  'libraryBatchTranscribedSkippedPending': _slotAlertBody,
  'libraryBatchTranscribedUnpersisted': _slotAlertBody,
  'libraryBatchTranscribedPartialNotice': _slotAlertBody,
  'libraryBatchTranscribedSummaryJoin': _slotAlertBody,
  'settingsAsrRecheckService': _slotSettingsRowTitle,
  'settingsAsrLocalDownloadFirstTooltip': _slotAlertBody,
  'settingsAsrLocalActiveModelMissing': _slotAlertBody,
  'settingsAsrLocalDownloadModelAction': _slotStatusMenuTitle,
  'settingsAsrLocalOfflineModelMissingOption': _slotSettingsRowTitle,
  'settingsAsrLocalOfflineModelMissingNotice': _slotAlertBody,
  'settingsAsrLocalOfflineModelResetFollow': _slotSettingsRowTitle,
  'hotwordsCorruptBanner': _slotAlertBody,
  'hotwordsCorruptResetAction': _slotSettingsRowTitle,
  'hotwordsRetryLoadAction': _slotSettingsRowTitle,
  'hotwordsCorruptResetDone': _slotAlertBody,
  'hotwordsCorruptConfirmTitle': _slotAlertTitle,
  'hotwordsCorruptConfirmBody': _slotAlertBody,
  'hotwordsCorruptConfirmAction': _slotLocalActionButton,

  // Wi-Fi export result sheet: staged title, conclusion, reasons and next
  // steps, diagnostics rows and footer actions.
  'wifiSheetTitleVerifying': _slotPopoverHeaderDetail,
  'wifiResultTitleSaved': _slotPopoverHeaderDetail,
  'wifiResultTitlePartial': _slotPopoverHeaderDetail,
  'wifiResultTitleNotConfirmed': _slotPopoverHeaderDetail,
  'wifiResultDetailsToggle': _slotPopoverRowTitle,
  'wifiResultDetailsColumnFile': _slotPopoverRowTitle,
  'wifiResultDetailsColumnStatus': _slotPopoverRowTitle,
  'wifiResultStatusIntegrityFailed': _slotPopoverRowTitle,
  'wifiResultStatusWavConversionFailed': _slotPopoverRowTitle,
  'wifiResultStatusOwnershipUnconfirmed': _slotPopoverRowTitle,
  'wifiResultStatusMissingOrUnusable': _slotPopoverRowTitle,
  'wifiResultCopyDiagnostics': _slotPopoverRowTitle,
  'wifiResultViewLocal': _slotPopoverRowTitle,
  'wifiSheetRetryExport': _slotPopoverRowTitle,
  'wifiSheetPreparingHotspot': _slotAlertBody,
  'wifiSheetVerifyingDetail': _slotAlertBody,
  'wifiResultSummarySaved': _slotAlertBody,
  'wifiResultSummaryPartial': _slotAlertBody,
  'wifiResultSummaryNotConfirmed': _slotAlertBody,
  'wifiResultSummaryMixed': _slotAlertBody,
  'wifiResultSummaryNoneSaved': _slotAlertBody,
  'wifiResultReasonIntegrityFailed': _slotAlertBody,
  'wifiResultReasonWavConversionFailed': _slotAlertBody,
  'wifiResultReasonOwnershipUnconfirmed': _slotAlertBody,
  'wifiResultReasonMissingOrUnusable': _slotAlertBody,
  'wifiResultNextStepRetry': _slotAlertBody,
  'wifiResultNextStepCheckLibrary': _slotAlertBody,
  'wifiResultNextStepOriginalsKept': _slotAlertBody,
  'wifiResultDiagnosticsCopied': _slotAlertBody,
  'errorExportOwnershipUnconfirmed': _slotAlertBody,
  'errorExportMissingOrUnusable': _slotAlertBody,
  'batchTaskDeviceDeletePreparing': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteRunning': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteVerifying': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteSucceeded': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeletePartial': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeletePartialHint': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteFailed': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteFailedLink': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteFailedLocked': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteFailedUnconfirmed': _slotSettingsRowSubtitle,
  'batchTaskDeviceDeleteFailedBusy': _slotSettingsRowSubtitle,
  'batchTaskLocalDeletePreparing': _slotSettingsRowSubtitle,
  'batchTaskLocalDeleteRunning': _slotSettingsRowSubtitle,
  'batchTaskLocalDeleteFailed': _slotSettingsRowSubtitle,
  'batchTaskDownloadingLabel': _slotSettingsRowSubtitle,
  'batchTaskTranscribingLabel': _slotSettingsRowSubtitle,
  'batchTaskItemSemantics': _slotSettingsRowSubtitle,
  'libraryStorageUpdating': _slotStatusPill,
};

/// Explicit per-key ceilings above the base slot cap, each with the reason
/// the copy cannot be shortened without losing required meaning.
const Map<String, int> _overrideCaps = <String, int>{
  // Settings row titles wider than 26 runes: the copy states the switch
  // semantics the settings tests and product copy rely on.
  'settingsAutoDeleteTitle': 36,
  'bridgeMonitorIdleSleepTitle': 32,
  'settingsWifiJoinModeTitle': 30,
  'settingsWifiJoinModeAuto': 23,
  'wifiSheetRetryAutoJoin': 26,
  'notifyTranscriptionDoneTitle': 29,
  'settingsAsrOptionFileModeAuto': 30,
  // The model-card tier badges state the tier and its target languages in
  // two parts; both Chinese/mixed tiers are wider than the 24-rune badge cap.
  'settingsAsrLocalTierDefault': 25,
  'settingsAsrLocalTierFlagship': 26,
  // The optional hotword field label names both concepts in one ellipsized
  // TextField label and is 29 runes wide.
  'settingsAsrLocalContextLabel': 29,

  // Settings row subtitles wider than 110 runes: these explain safety and
  // privacy behavior in full sentences and are expected to wrap.
  'settingsWifiCapabilityUnnamed': 126,
  'connectionAutoRestoreGuardSubtitle': 380,
  'startupSilentStartSubtitle': 126,
  'startupHideOnCloseSubtitleOff': 111,

  // Native accessibility text and the unbind confirmation alert live in the
  // menu-bar domain but are not single-line rows. `menuAxError` can carry a
  // reason sentence (current 45 runes); the unbind alert body is bounded by
  // the alert-body ceiling (current values 53 / 57 / 40 / 77 runes).
  'menuAxError': 120,
  'menuUnbindBody1': 160,
  'menuUnbindBody2': 160,
  'menuUnbindBody3': 160,
  'menuUnbindBody4': 160,
};

/// English values that intentionally begin or end with a space because they
/// are concatenated next to a number or another fragment. They must stay
/// byte-identical so the surrounding text still reads correctly.
const Map<String, String> _intentionalEdgeWhitespace = <String, String>{
  'menuBatteryChargingShort': ' charging',
  'menuBatteryChargingSuffix': ' (charging)',
  'menuRowUnavailableSuffix': ' (unavailable)',
  'menuAxListSeparator': ', ',
  'wifiSheetRejectedListSeparator': ', ',
};

/// The two language-row keys are the only English values allowed to contain
/// Chinese characters: each names a language in its own script.
const Set<String> _cjkWhitelist = <String>{
  'settingsLanguageTitle',
  'settingsLanguageZh',
};

/// Forbidden substrings that must never appear in user copy. Adjacent string
/// literals keep the banned words out of this source file while producing
/// the exact needles at compile time.
const List<String> _forbiddenTokens = <String>[
  'asr/'
      'env',
  'asr/'
      'models',
  'asr/'
      'serve',
  'asr/'
      'docs',
  '.ve'
      'nv',
  'ven'
      'v/',
  'py'
      'thon',
  'asr_'
      'helper',
  'asr/'
      'scripts',
  'soundcore_'
      'asr_',
  'asr_'
      'py'
      'thon',
  'models'
      '/',
  'check'
      'point',
  'GG'
      'UF',
  'whis'
      'per',
  'fun'
      'asr',
  'sense'
      'voice',
  'soni'
      'ox',
  'mo'
      'ss',
  'apple'
      'speech',
  'apple_'
      'speech',
  'stt'
      'provider',
  'speech_'
      'recogn',
  'speech_'
      'to_'
      'text',
  'Api'
      'Key',
];

/// Product, device, protocol, file and path identifiers from the wording
/// guide. Whenever a Chinese value contains one of these identifiers, the
/// English value must keep the same identifier verbatim.
const List<String> _preservedIdentifiers = <String>[
  'D3200 Bridge',
  'soundcore Work',
  'D3200Mic.driver',
  'D3200',
  'soundcore',
  'Typeless',
  'Auto-detect',
  'Finder',
  'OpenAI',
  'Qwen3-ASR',
  'WAV',
  'Opus',
  'Ogg',
  'BLE',
  'PCM16',
  '48 kHz',
  'RMS',
  'dBFS',
  'dBm',
  'SSID',
  'API Key',
  '/inference',
  '/v1',
  '.opus',
  '.wav',
  '.opus.bin',
  '.part',
  '.incomplete',
  'Documents/AnkerRecorder/exports',
  'Library/Logs/soundcore-bridge.log',
  '17890',
  'http://127.0.0.1:8390',
  'http://127.0.0.1:8080',
  'app_settings.json',
  'pcm2blackhole',
];

final RegExp _cjk = RegExp(r'[\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff]');
final RegExp _fullWidthPunctuation = RegExp(r'[\u3000-\u303f\uff00-\uffef]');

void main() {
  late Map<String, dynamic> zhRaw;
  late Map<String, dynamic> enRaw;
  late Map<String, String> zh;
  late Map<String, String> en;

  setUpAll(() {
    zhRaw = _readArb('lib/l10n/app_zh.arb');
    enRaw = _readArb('lib/l10n/app_en.arb');
    zh = _values(zhRaw);
    en = _values(enRaw);
  });

  test('both ARB catalogs parse and agree on their message keys', () {
    expect(enRaw, isA<Map<String, dynamic>>());
    expect(zhRaw, isA<Map<String, dynamic>>());
    expect(en.length, greaterThanOrEqualTo(65));
    expect(zh.length, greaterThanOrEqualTo(65));
    expect(
      en.keys.toSet(),
      zh.keys.toSet(),
      reason:
          'missing in en: ${zh.keys.toSet().difference(en.keys.toSet())}; '
          'missing in zh: ${en.keys.toSet().difference(zh.keys.toSet())}',
    );
    for (final entry in en.entries) {
      expect(
        entry.value.trim(),
        isNotEmpty,
        reason: 'en:${entry.key} must not be empty',
      );
    }
    for (final entry in zh.entries) {
      expect(
        entry.value.trim(),
        isNotEmpty,
        reason: 'zh:${entry.key} must not be empty',
      );
    }
  });

  test('explicit slot and exception tables match real ARB keys', () {
    final missing = <String>[];
    for (final key in <String>{
      ..._slotFor.keys,
      ..._overrideCaps.keys,
      ..._intentionalEdgeWhitespace.keys,
    }) {
      if (!en.containsKey(key)) missing.add('en:$key');
      if (!zh.containsKey(key)) missing.add('zh:$key');
    }
    expect(
      missing,
      isEmpty,
      reason:
          'Explicit budget entries must reference keys present in both ARB '
          'files:\n${missing.join('\n')}',
    );

    for (final entry in _slotFor.entries) {
      expect(
        _slotCaps.containsKey(entry.value),
        isTrue,
        reason: 'slot "${entry.value}" for ${entry.key} has no cap',
      );
    }
    for (final entry in _overrideCaps.entries) {
      final base = _slotCaps[_slotOf(entry.key)]!;
      expect(
        entry.value,
        greaterThanOrEqualTo(base),
        reason:
            'override cap for ${entry.key} (${entry.value}) must not be '
            'stricter than its ${_slotOf(entry.key)} slot cap ($base)',
      );
    }
  });

  test('slot table is fully exercised and keeps tight keys classified', () {
    final used = <String>{for (final key in en.keys) _slotOf(key)};
    expect(
      used,
      _slotCaps.keys.toSet(),
      reason:
          'every slot class must classify at least one key; unused: '
          '${_slotCaps.keys.toSet().difference(used)}',
    );
    expect(_slotOf('homeQueuedStartPending'), _slotPopoverHeaderDetail);
    expect(_slotOf('snapshotStatusDeviceButtonTake'), _slotPopoverHeaderDetail);
    expect(
      _slotOf('snapshotStatusDeviceButtonTakePaused'),
      _slotPopoverHeaderDetail,
    );
    expect(_slotOf('snapshotStatusTakeUnconfirmed'), _slotPopoverHeaderDetail);
    expect(_slotOf('menuStateTakeUnknown'), _slotPopoverHeaderState);
    expect(_slotOf('detailDeviceTakeTitle'), _slotPopoverHeaderState);
    expect(_slotOf('menuProfileFar'), _slotPopoverProfileChip);
    expect(_slotOf('menuStartRecording'), _slotPopoverRowTitle);
    expect(_slotOf('menuQuitApp'), _slotStatusMenuTitle);
    expect(_slotOf('navHome'), _slotNavLabel);
    expect(_slotOf('homeWorkbenchTitle'), _slotWorkbenchTitle);
    expect(_slotOf('deviceBoundOnDevice'), _slotStatusPill);
    expect(_slotOf('deviceSyncClock'), _slotNarrowGridButton);
    expect(_slotOf('asrConfigModeAuto'), _slotSegmented3);
    expect(_slotOf('asrConfigProtocolOpenAi'), _slotSegmented2);
    expect(_slotOf('detailTranslationLabel'), _slotSegmented2);
    expect(_slotOf('settingsAutoDeleteTitle'), _slotSettingsRowTitle);
    expect(_slotOf('settingsAutoDeleteSubtitle'), _slotSettingsRowSubtitle);
    expect(_slotOf('settingsAsrModeOff'), _slotSegmented3);
    expect(_slotOf('settingsAsrLocalTierMultilingual'), _slotAsrBadge);
    expect(_slotOf('settingsAsrAutoSubtitle'), _slotSettingsRowSubtitle);
    expect(_slotOf('settingsAsrLocalModelUpgraded'), _slotAlertBody);
    expect(_slotOf('settingsAsrLocalFilesLine'), _slotLocalModelMeta);
    expect(_slotOf('settingsAsrLocalContextLabel'), _slotSettingsRowTitle);
    expect(_slotOf('settingsAsrLocalContextHint'), _slotSettingsRowSubtitle);
    expect(_slotOf('settingsAsrLocalContextHelp'), _slotAlertBody);
    expect(_slotOf('noticeLowBatteryTitle'), _slotAlertTitle);
    expect(_slotOf('detailDeviceTakeHint'), _slotAlertTitle);
    expect(_slotOf('noticeLowBatteryBody'), _slotAlertBody);
    expect(_slotOf('wavCleanupDeleteDialogBody'), _slotProse);
  });

  test('English copy stays within its layout slot length budget', () {
    final violations = <String>[];
    final keys = en.keys.toList()..sort();
    for (final key in keys) {
      final slot = _slotOf(key);
      final hasOverride = _overrideCaps.containsKey(key);
      final cap = hasOverride ? _overrideCaps[key]! : _slotCaps[slot]!;
      final length = en[key]!.runes.length;
      if (length > cap) {
        violations.add(
          'en:$key -> $length runes > budget $cap '
          '[$slot${hasOverride ? ' exception' : ''}]: "${en[key]}"',
        );
      }
    }
    expect(
      violations,
      isEmpty,
      reason:
          'English copy exceeds its layout slot budget. Shorten the copy or '
          'register a justified exception:\n${violations.join('\n')}',
    );
  });

  test('English copy contains no forbidden runtime, model, or brand token', () {
    final hits = <String>[];
    for (final entry in en.entries) {
      final lower = entry.value.toLowerCase();
      for (final token in _forbiddenTokens) {
        if (lower.contains(token.toLowerCase())) {
          hits.add('en:${entry.key} contains forbidden token "$token"');
        }
      }
    }
    expect(
      hits,
      isEmpty,
      reason:
          'English copy must not mention forbidden runtime or model tokens:\n'
          '${hits.join('\n')}',
    );
  });

  test('English copy keeps identifiers that appear in the Chinese value', () {
    final violations = <String>[];
    var checkedIdentifiers = 0;
    for (final entry in zh.entries) {
      final enValue = en[entry.key]!;
      for (final identifier in _preservedIdentifiers) {
        if (!entry.value.contains(identifier)) continue;
        checkedIdentifiers++;
        if (!enValue.contains(identifier)) {
          violations.add(
            'zh:${entry.key} contains "$identifier" but en is "$enValue"',
          );
        }
      }
    }
    expect(
      violations,
      isEmpty,
      reason:
          'Product, device, protocol, file, and path identifiers must not be '
          'translated:\n${violations.join('\n')}',
    );
    expect(
      checkedIdentifiers,
      greaterThan(0),
      reason: 'positive control: at least one preserved identifier is present',
    );
    expect(zh['menuQuitApp'], contains('D3200 Bridge'));
    expect(en['menuQuitApp'], contains('D3200 Bridge'));
  });

  test('English copy has no CJK outside the two language-row keys', () {
    for (final entry in en.entries) {
      if (_cjkWhitelist.contains(entry.key)) continue;
      expect(
        _cjk.hasMatch(entry.value),
        isFalse,
        reason: 'en:${entry.key} contains CJK: "${entry.value}"',
      );
    }
    expect(
      en['settingsLanguageTitle'],
      '语言 / Language',
      reason: 'the language row names its own script in every locale',
    );
    expect(en['settingsLanguageZh'], '简体中文');
  });

  test('English copy uses curly quotes and no straight apostrophe', () {
    for (final entry in en.entries) {
      expect(
        entry.value,
        isNot(contains("'")),
        reason:
            'en:${entry.key} must use the curly apostrophe (U+2019), not a '
            'straight apostrophe: "${entry.value}"',
      );
    }
    expect(
      en['menuUnbindBody4'],
      contains('\u2019'),
      reason: 'positive control: the English possessive uses U+2019',
    );
  });

  test('English copy contains no full-width CJK punctuation', () {
    for (final entry in en.entries) {
      expect(
        _fullWidthPunctuation.hasMatch(entry.value),
        isFalse,
        reason:
            'en:${entry.key} contains full-width punctuation: '
            '"${entry.value}"',
      );
    }
  });

  test('English copy has no accidental leading or trailing whitespace', () {
    for (final key in _intentionalEdgeWhitespace.keys) {
      expect(
        en.containsKey(key),
        isTrue,
        reason: 'documented edge-whitespace key $key is missing from en',
      );
    }
    for (final entry in en.entries) {
      final documented = _intentionalEdgeWhitespace[entry.key];
      if (documented != null) {
        expect(
          entry.value,
          documented,
          reason:
              'en:${entry.key} must keep its documented surrounding space '
              'byte-for-byte',
        );
        continue;
      }
      expect(
        entry.value,
        entry.value.trim(),
        reason:
            'en:${entry.key} has accidental leading or trailing whitespace: '
            '"${entry.value}"',
      );
    }
  });
}

String _slotOf(String key) => _slotFor[key] ?? _prefixSlot(key);

String _prefixSlot(String key) {
  if (key.startsWith('menu')) return _slotStatusMenuTitle;
  if (key.startsWith('nav')) return _slotNavLabel;
  if (key.startsWith('notice') && key.endsWith('Title')) return _slotAlertTitle;
  if (key.startsWith('notice') && key.endsWith('Body')) return _slotAlertBody;
  if (key.startsWith('asrConfigMode')) return _slotSegmented3;
  if (key.startsWith('asrConfigProtocol')) return _slotSegmented2;
  return _slotProse;
}

Map<String, dynamic> _readArb(String path) {
  final raw = File(path).readAsStringSync();
  final decoded = jsonDecode(raw);
  expect(
    decoded,
    isA<Map<String, dynamic>>(),
    reason: '$path must contain a JSON object',
  );
  return decoded as Map<String, dynamic>;
}

Map<String, String> _values(Map<String, dynamic> arb) {
  final result = <String, String>{};
  for (final entry in arb.entries) {
    if (entry.key.startsWith('@')) continue;
    expect(
      entry.value,
      isA<String>(),
      reason: 'ARB value for ${entry.key} must be a string',
    );
    result[entry.key] = entry.value as String;
  }
  return result;
}
