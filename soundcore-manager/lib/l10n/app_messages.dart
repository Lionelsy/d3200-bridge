import 'package:flutter/foundation.dart';

import 'app_l10n.dart';

/// Semantic category of a controller status message, independent of the
/// localized text. Control flow reads this instead of comparing translated
/// strings.
enum StatusKind {
  preparingDevice,
  playing,
  preparingPlayback,
  listingFiles,
  recording,
  batchOutcome,
}

/// A user-facing message that can be rendered in any locale.
///
/// Parameterless catalog messages in [M] are singletons and can be compared
/// with `identical`; parameterized messages carry a stable ARB [key] and
/// placeholder [args] and compare by value. [build] never participates in
/// equality.
@immutable
class UserMessage {
  const UserMessage({
    required this.key,
    required this.build,
    this.args = const <String, Object>{},
    this.statusKind,
    this.includesAction = false,
  });

  /// Stable ARB key of this message.
  final String key;

  /// Placeholder values substituted into the localized template.
  final Map<String, Object> args;

  /// Semantic category for controller status updates, if any.
  final StatusKind? statusKind;

  /// Whether the copy already tells the user what to do next (for example
  /// "Try again." or "Reconnect."), so error helpers do not append a retry
  /// hint.
  final bool includesAction;

  /// Renders the localized text for [l] with this message's [args].
  final String Function(AppLocalizations l, Map<String, Object> args) build;

  /// Semantic category alias for callers that read the message kind.
  StatusKind? get kind => statusKind;

  /// The message text in the locale of [l].
  String text(AppLocalizations l) => build(l, args);

  @override
  String toString() => text(AppL10n.current);

  @override
  bool operator ==(Object other) =>
      other is UserMessage && other.key == key && mapEquals(other.args, args);

  @override
  int get hashCode => Object.hash(
    key,
    Object.hashAllUnordered(
      args.entries.map((entry) => Object.hash(entry.key, entry.value)),
    ),
  );
}

/// A user-facing error whose copy can be re-rendered in the current locale.
class UserFacingException implements Exception {
  const UserFacingException(this.message);

  final UserMessage message;

  @override
  String toString() => message.text(AppL10n.current);
}

/// Canonical message catalog shared by controller and service layers.
///
/// Each entry pairs an ARB key with the optional placeholder arguments used to
/// render it. Messages are never assembled from localized fragments.
abstract final class M {
  // Status messages with a semantic [StatusKind].

  static final UserMessage preparingDevice = UserMessage(
    key: 'statusPreparingDevice',
    statusKind: StatusKind.preparingDevice,
    build: (l, _) => l.statusPreparingDevice,
  );

  static final UserMessage playing = UserMessage(
    key: 'statusPlaying',
    statusKind: StatusKind.playing,
    build: (l, _) => l.statusPlaying,
  );

  /// [sec] is the already formatted seconds value (for example `60.0`).
  static UserMessage playingAt(String sec) => UserMessage(
    key: 'statusPlayingAt',
    args: <String, Object>{'sec': sec},
    statusKind: StatusKind.playing,
    build: (l, args) => l.statusPlayingAt(args['sec'] as String),
  );

  static final UserMessage preparingPlayback = UserMessage(
    key: 'statusPreparingPlayback',
    statusKind: StatusKind.preparingPlayback,
    build: (l, _) => l.statusPreparingPlayback,
  );

  static final UserMessage listingFiles = UserMessage(
    key: 'statusListingFiles',
    statusKind: StatusKind.listingFiles,
    build: (l, _) => l.statusListingFiles,
  );

  static final UserMessage recording = UserMessage(
    key: 'statusRecording',
    statusKind: StatusKind.recording,
    build: (l, _) => l.statusRecording,
  );

  static UserMessage recordingFile(int fileId) => UserMessage(
    key: 'statusRecordingFile',
    args: <String, Object>{'fileId': fileId},
    statusKind: StatusKind.recording,
    build: (l, args) => l.statusRecordingFile(args['fileId'] as int),
  );

  // Errors that are cleared by message identity.

  static final UserMessage exportWavFailed = UserMessage(
    key: 'errorExportWavFailed',
    includesAction: true,
    build: (l, _) => l.errorExportWavFailed,
  );

  static final UserMessage preparePlaybackFailed = UserMessage(
    key: 'errorPreparePlaybackFailed',
    includesAction: true,
    build: (l, _) => l.errorPreparePlaybackFailed,
  );

  static final UserMessage deviceNoResponse = UserMessage(
    key: 'errorDeviceNoResponse',
    includesAction: true,
    build: (l, _) => l.errorDeviceNoResponse,
  );

  static final UserMessage deviceSerialMismatch = UserMessage(
    key: 'errorDeviceSerialMismatch',
    includesAction: true,
    build: (l, _) => l.errorDeviceSerialMismatch,
  );

  // Status messages without a [StatusKind].

  static final UserMessage saved = UserMessage(
    key: 'statusSaved',
    build: (l, _) => l.statusSaved,
  );

  static final UserMessage appExiting = UserMessage(
    key: 'statusAppExiting',
    build: (l, _) => l.statusAppExiting,
  );

  static UserMessage saveFailed(Object error) => UserMessage(
    key: 'errorSaveFailed',
    args: <String, Object>{'error': '$error'},
    build: (l, args) => l.errorSaveFailed(args['error'] as String),
  );

  static final UserMessage exportCancelled = UserMessage(
    key: 'statusExportCancelled',
    build: (l, _) => l.statusExportCancelled,
  );

  static final UserMessage connecting = UserMessage(
    key: 'menuStateConnecting',
    build: (l, _) => l.menuStateConnecting,
  );

  static final UserMessage connected = UserMessage(
    key: 'menuStateConnected',
    build: (l, _) => l.menuStateConnected,
  );

  static final UserMessage notConnected = UserMessage(
    key: 'menuStateDisconnected',
    build: (l, _) => l.menuStateDisconnected,
  );

  // Optimistic status labels for interactive BLE commands.

  static final UserMessage startingRecording = UserMessage(
    key: 'statusStartingRecording',
    build: (l, _) => l.statusStartingRecording,
  );

  static final UserMessage gettingDeviceInfo = UserMessage(
    key: 'statusGettingDeviceInfo',
    build: (l, _) => l.statusGettingDeviceInfo,
  );

  static final UserMessage syncingClock = UserMessage(
    key: 'statusSyncingClock',
    build: (l, _) => l.statusSyncingClock,
  );

  static final UserMessage pausingRecording = UserMessage(
    key: 'statusPausingRecording',
    build: (l, _) => l.statusPausingRecording,
  );

  static final UserMessage resumingRecording = UserMessage(
    key: 'statusResumingRecording',
    build: (l, _) => l.statusResumingRecording,
  );

  static final UserMessage stoppingRecording = UserMessage(
    key: 'statusStoppingRecording',
    build: (l, _) => l.statusStoppingRecording,
  );

  static final UserMessage binding = UserMessage(
    key: 'statusBinding',
    build: (l, _) => l.statusBinding,
  );

  static final UserMessage unbinding = UserMessage(
    key: 'statusUnbinding',
    build: (l, _) => l.statusUnbinding,
  );

  static final UserMessage factoryReset = UserMessage(
    key: 'statusFactoryReset',
    build: (l, _) => l.statusFactoryReset,
  );

  static final UserMessage enablingFindMy = UserMessage(
    key: 'statusEnablingFindMy',
    build: (l, _) => l.statusEnablingFindMy,
  );

  static final UserMessage disablingFindMy = UserMessage(
    key: 'statusDisablingFindMy',
    build: (l, _) => l.statusDisablingFindMy,
  );

  // Error messages used by controller and service layers.

  static final UserMessage allExported = UserMessage(
    key: 'errorAllExported',
    build: (l, _) => l.errorAllExported,
  );

  static final UserMessage autoTransferBusy = UserMessage(
    key: 'errorAutoTransferBusy',
    includesAction: true,
    build: (l, _) => l.errorAutoTransferBusy,
  );

  static UserMessage autoTransferFailed(int count) => UserMessage(
    key: 'errorAutoTransferFailed',
    args: <String, Object>{'count': count},
    includesAction: true,
    build: (l, args) => l.errorAutoTransferFailed(args['count'] as int),
  );

  static final UserMessage batchDownloadBusy = UserMessage(
    key: 'errorBatchDownloadBusy',
    includesAction: true,
    build: (l, _) => l.errorBatchDownloadBusy,
  );

  static final UserMessage batchDownloadInProgressExport = UserMessage(
    key: 'errorBatchDownloadInProgressExport',
    includesAction: true,
    build: (l, _) => l.errorBatchDownloadInProgressExport,
  );

  static UserMessage batchDownloadIncomplete(int count) => UserMessage(
    key: 'errorBatchDownloadIncomplete',
    args: <String, Object>{'count': count},
    build: (l, args) => l.errorBatchDownloadIncomplete(args['count'] as int),
  );

  static final UserMessage batchDownloadStoppedDisconnected = UserMessage(
    key: 'errorBatchDownloadStoppedDisconnected',
    build: (l, _) => l.errorBatchDownloadStoppedDisconnected,
  );

  static final UserMessage batchDownloadStoppedRecordingInUse = UserMessage(
    key: 'errorBatchDownloadStoppedRecordingInUse',
    build: (l, _) => l.errorBatchDownloadStoppedRecordingInUse,
  );

  static final UserMessage bindConfirmUnconfirmedReconnect = UserMessage(
    key: 'errorBindConfirmUnconfirmed',
    includesAction: true,
    build: (l, _) => l.errorBindConfirmUnconfirmed,
  );

  static final UserMessage bindFailedReconnect = UserMessage(
    key: 'errorBindFailed',
    includesAction: true,
    build: (l, _) => l.errorBindFailed,
  );

  static final UserMessage bindUnconfirmedReconnect = UserMessage(
    key: 'errorBindUnconfirmed',
    includesAction: true,
    build: (l, _) => l.errorBindUnconfirmed,
  );

  static final UserMessage blockedTakeUnknown = UserMessage(
    key: 'libraryBlockedTakeUnknown',
    includesAction: true,
    build: (l, _) => l.libraryBlockedTakeUnknown,
  );

  static final UserMessage blockedTransferBusy = UserMessage(
    key: 'libraryBlockedTransferBusy',
    includesAction: true,
    build: (l, _) => l.libraryBlockedTransferBusy,
  );

  static final UserMessage blockedWaitForSave = UserMessage(
    key: 'libraryBlockedWaitForSave',
    includesAction: true,
    build: (l, _) => l.libraryBlockedWaitForSave,
  );

  static final UserMessage transferBusyRetry = UserMessage(
    key: 'errorTransferBusyRetry',
    includesAction: true,
    build: (l, _) => l.errorTransferBusyRetry,
  );

  static final UserMessage deviceDeleteConfirming = UserMessage(
    key: 'errorDeviceDeleteConfirming',
    includesAction: true,
    build: (l, _) => l.errorDeviceDeleteConfirming,
  );

  static final UserMessage fileGoneRefresh = UserMessage(
    key: 'errorFileGoneRefresh',
    includesAction: true,
    build: (l, _) => l.errorFileGoneRefresh,
  );

  static final UserMessage localDirInaccessible = UserMessage(
    key: 'errorLocalDirInaccessible',
    includesAction: true,
    build: (l, _) => l.errorLocalDirInaccessible,
  );

  static final UserMessage cannotStartRecording = UserMessage(
    key: 'errorCannotStartRecording',
    build: (l, _) => l.errorCannotStartRecording,
  );

  static final UserMessage clockSyncFailed = UserMessage(
    key: 'errorClockSyncFailed',
    build: (l, _) => l.errorClockSyncFailed,
  );

  static final UserMessage connectBleFirst = UserMessage(
    key: 'errorConnectBleFirst',
    includesAction: true,
    build: (l, _) => l.errorConnectBleFirst,
  );

  static final UserMessage connectBlockedRecording = UserMessage(
    key: 'errorConnectBlockedRecording',
    includesAction: true,
    build: (l, _) => l.errorConnectBlockedRecording,
  );

  static final UserMessage connectionLost = UserMessage(
    key: 'errorConnectionInterrupted',
    build: (l, _) => l.errorConnectionInterrupted,
  );

  static final UserMessage deleteAfterSave = UserMessage(
    key: 'errorDeleteAfterSave',
    includesAction: true,
    build: (l, _) => l.errorDeleteAfterSave,
  );

  static final UserMessage deleteUnconfirmedReconnect = UserMessage(
    key: 'errorDeleteUnconfirmedReconnect',
    includesAction: true,
    build: (l, _) => l.errorDeleteUnconfirmedReconnect,
  );

  static UserMessage deleteUnconfirmedRefresh(int count) => UserMessage(
    key: 'errorDeleteUnconfirmedRefresh',
    args: <String, Object>{'count': count},
    includesAction: true,
    build: (l, args) => l.errorDeleteUnconfirmedRefresh(args['count'] as int),
  );

  static final UserMessage deleteUnconfirmedRetry = UserMessage(
    key: 'errorDeleteUnconfirmedRetry',
    includesAction: true,
    build: (l, _) => l.errorDeleteUnconfirmedRetry,
  );

  static final UserMessage deviceAlreadyRecordingError = UserMessage(
    key: 'errorDeviceAlreadyRecording',
    includesAction: true,
    build: (l, _) => l.errorDeviceAlreadyRecording,
  );

  static final UserMessage deviceBusyLater = UserMessage(
    key: 'errorDeviceBusyLater',
    includesAction: true,
    build: (l, _) => l.errorDeviceBusyLater,
  );

  static final UserMessage deviceBusyPressAgain = UserMessage(
    key: 'errorDeviceBusyPressAgain',
    includesAction: true,
    build: (l, _) => l.errorDeviceBusyPressAgain,
  );

  static final UserMessage deviceMayBeRecording = UserMessage(
    key: 'errorDeviceMayBeRecording',
    includesAction: true,
    build: (l, _) => l.errorDeviceMayBeRecording,
  );

  static final UserMessage deviceMayStillRecord = UserMessage(
    key: 'errorDeviceMayStillRecord',
    includesAction: true,
    build: (l, _) => l.errorDeviceMayStillRecord,
  );

  static final UserMessage deviceNotInScan = UserMessage(
    key: 'errorDeviceNotInScan',
    includesAction: true,
    build: (l, _) => l.errorDeviceNotInScan,
  );

  static final UserMessage deviceNotReadyLive = UserMessage(
    key: 'errorDeviceNotReadyLive',
    build: (l, _) => l.errorDeviceNotReadyLive,
  );

  static final UserMessage deviceRejectedDelete = UserMessage(
    key: 'settingsDeviceRecheckReasonAckRejected',
    build: (l, _) => l.settingsDeviceRecheckReasonAckRejected,
  );

  static final UserMessage deviceResetFailed = UserMessage(
    key: 'errorDeviceResetFailed',
    build: (l, _) => l.errorDeviceResetFailed,
  );

  static final UserMessage deviceStillRecordingDisconnect = UserMessage(
    key: 'errorDeviceStillRecordingDisconnect',
    includesAction: true,
    build: (l, _) => l.errorDeviceStillRecordingDisconnect,
  );

  static final UserMessage deviceWifiNotReady = UserMessage(
    key: 'errorDeviceWifiNotReady',
    includesAction: true,
    build: (l, _) => l.errorDeviceWifiNotReady,
  );

  static final UserMessage disconnectBlockedRecording = UserMessage(
    key: 'errorDisconnectBlockedRecording',
    includesAction: true,
    build: (l, _) => l.errorDisconnectBlockedRecording,
  );

  static final UserMessage disconnectedReconnect = UserMessage(
    key: 'errorDisconnectedReconnect',
    includesAction: true,
    build: (l, _) => l.errorDisconnectedReconnect,
  );

  static final UserMessage downloadFailed = UserMessage(
    key: 'errorDownloadFailed',
    includesAction: true,
    build: (l, _) => l.errorDownloadFailed,
  );

  static final UserMessage errorSaveThenRetry = UserMessage(
    key: 'errorSaveThenRetry',
    includesAction: true,
    build: (l, _) => l.errorSaveThenRetry,
  );

  static final UserMessage exportIntegrityFailed = UserMessage(
    key: 'errorExportIntegrityFailed',
    includesAction: true,
    build: (l, _) => l.errorExportIntegrityFailed,
  );

  static final UserMessage exportNoUsableFiles = UserMessage(
    key: 'errorExportNoUsableFiles',
    includesAction: true,
    build: (l, _) => l.errorExportNoUsableFiles,
  );

  static final UserMessage exportOwnershipUnconfirmed = UserMessage(
    key: 'errorExportOwnershipUnconfirmed',
    includesAction: true,
    build: (l, _) => l.errorExportOwnershipUnconfirmed,
  );

  static final UserMessage exportMissingOrUnusable = UserMessage(
    key: 'errorExportMissingOrUnusable',
    includesAction: true,
    build: (l, _) => l.errorExportMissingOrUnusable,
  );

  static final UserMessage exportWavConversionFailed = UserMessage(
    key: 'errorExportWavConversionFailed',
    includesAction: true,
    build: (l, _) => l.errorExportWavConversionFailed,
  );

  static final UserMessage exportWavConversionPartial = UserMessage(
    key: 'errorExportWavConversionPartial',
    includesAction: true,
    build: (l, _) => l.errorExportWavConversionPartial,
  );

  static final UserMessage exportingCannotConnect = UserMessage(
    key: 'errorExportingCannotConnect',
    includesAction: true,
    build: (l, _) => l.errorExportingCannotConnect,
  );

  static final UserMessage exportingCannotStart = UserMessage(
    key: 'errorExportingCannotStart',
    includesAction: true,
    build: (l, _) => l.errorExportingCannotStart,
  );

  static final UserMessage fileEmptyCannotPlay = UserMessage(
    key: 'errorFileEmptyCannotPlay',
    build: (l, _) => l.errorFileEmptyCannotPlay,
  );

  static final UserMessage fileListRejectedFirmware = UserMessage(
    key: 'errorFileListRejectedFirmware',
    build: (l, _) => l.errorFileListRejectedFirmware,
  );

  static final UserMessage listFilesFailed = UserMessage(
    key: 'errorListFilesFailed',
    includesAction: true,
    build: (l, _) => l.errorListFilesFailed,
  );

  static final UserMessage loadAllRecordingsFailed = UserMessage(
    key: 'errorLoadAllRecordingsFailed',
    includesAction: true,
    build: (l, _) => l.errorLoadAllRecordingsFailed,
  );

  static final UserMessage noFilesSelected = UserMessage(
    key: 'errorNoFilesSelected',
    build: (l, _) => l.errorNoFilesSelected,
  );

  static final UserMessage noSavedDevice = UserMessage(
    key: 'errorNoSavedDevice',
    includesAction: true,
    build: (l, _) => l.errorNoSavedDevice,
  );

  static final UserMessage notConnectedDeleteAfterSave = UserMessage(
    key: 'errorNotConnectedDeleteAfterSave',
    build: (l, _) => l.errorNotConnectedDeleteAfterSave,
  );

  static final UserMessage notDecryptedCannotPlay = UserMessage(
    key: 'recordingRowNotDecrypted',
    build: (l, _) => l.recordingRowNotDecrypted,
  );

  static final UserMessage pairBlockedRecording = UserMessage(
    key: 'devicePairBlockedRecording',
    includesAction: true,
    build: (l, _) => l.devicePairBlockedRecording,
  );

  static final UserMessage pausedResumeOrStop = UserMessage(
    key: 'errorPausedResumeOrStop',
    includesAction: true,
    build: (l, _) => l.errorPausedResumeOrStop,
  );

  static final UserMessage playbackControlFailed = UserMessage(
    key: 'errorPlaybackControlFailed',
    includesAction: true,
    build: (l, _) => l.errorPlaybackControlFailed,
  );

  static final UserMessage playbackFailedRedownload = UserMessage(
    key: 'errorPlaybackFailedRedownload',
    includesAction: true,
    build: (l, _) => l.errorPlaybackFailedRedownload,
  );

  static final UserMessage playbackSpeedFailed = UserMessage(
    key: 'errorPlaybackSpeedFailed',
    includesAction: true,
    build: (l, _) => l.errorPlaybackSpeedFailed,
  );

  static final UserMessage previousRecordingSaving = UserMessage(
    key: 'errorPreviousRecordingSaving',
    includesAction: true,
    build: (l, _) => l.errorPreviousRecordingSaving,
  );

  static final UserMessage previousSaveTimeout = UserMessage(
    key: 'errorPreviousSaveTimeout',
    includesAction: true,
    build: (l, _) => l.errorPreviousSaveTimeout,
  );

  static final UserMessage recordingInUse = UserMessage(
    key: 'errorRecordingInUse',
    build: (l, _) => l.errorRecordingInUse,
  );

  static final UserMessage recordingNotFoundRedownload = UserMessage(
    key: 'errorRecordingNotFoundRedownload',
    includesAction: true,
    build: (l, _) => l.errorRecordingNotFoundRedownload,
  );

  static final UserMessage refreshTimeout = UserMessage(
    key: 'errorRefreshTimeout',
    includesAction: true,
    build: (l, _) => l.errorRefreshTimeout,
  );

  static final UserMessage saveBeforeExport = UserMessage(
    key: 'errorSaveBeforeExport',
    includesAction: true,
    build: (l, _) => l.errorSaveBeforeExport,
  );

  static final UserMessage saveBeforeReset = UserMessage(
    key: 'errorSaveBeforeReset',
    includesAction: true,
    build: (l, _) => l.errorSaveBeforeReset,
  );

  static final UserMessage savedBeforePlay = UserMessage(
    key: 'recordingEmptyHintFinalizing',
    build: (l, _) => l.recordingEmptyHintFinalizing,
  );

  static final UserMessage savingTryAgainButton = UserMessage(
    key: 'errorSavingTryAgainButton',
    includesAction: true,
    build: (l, _) => l.errorSavingTryAgainButton,
  );

  static final UserMessage seekFailed = UserMessage(
    key: 'errorSeekFailed',
    includesAction: true,
    build: (l, _) => l.errorSeekFailed,
  );

  static final UserMessage selectedExported = UserMessage(
    key: 'errorSelectedExported',
    build: (l, _) => l.errorSelectedExported,
  );

  static final UserMessage shortcutConnectionEnding = UserMessage(
    key: 'errorShortcutConnectionEnding',
    includesAction: true,
    build: (l, _) => l.errorShortcutConnectionEnding,
  );

  static final UserMessage shortcutNoBoundDevice = UserMessage(
    key: 'errorShortcutNoBoundDevice',
    includesAction: true,
    build: (l, _) => l.errorShortcutNoBoundDevice,
  );

  static final UserMessage shortcutScanTimeout = UserMessage(
    key: 'errorShortcutScanTimeout',
    includesAction: true,
    build: (l, _) => l.errorShortcutScanTimeout,
  );

  static final UserMessage shortcutTargetChanged = UserMessage(
    key: 'errorShortcutTargetChanged',
    includesAction: true,
    build: (l, _) => l.errorShortcutTargetChanged,
  );

  static final UserMessage transcriptionInProgress = UserMessage(
    key: 'errorTranscriptionInProgress',
    includesAction: true,
    build: (l, _) => l.errorTranscriptionInProgress,
  );

  static final UserMessage unbindFailedReconnect = UserMessage(
    key: 'errorUnbindFailed',
    includesAction: true,
    build: (l, _) => l.errorUnbindFailed,
  );

  static final UserMessage unbindUnconfirmedReconnect = UserMessage(
    key: 'errorUnbindUnconfirmed',
    includesAction: true,
    build: (l, _) => l.errorUnbindUnconfirmed,
  );

  static final UserMessage wavCleanupRunning = UserMessage(
    key: 'wavCleanupStateCleanupRunning',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateCleanupRunning,
  );

  static final UserMessage wavCleanupRecordingInUse = UserMessage(
    key: 'wavCleanupStateRecordingInUse',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateRecordingInUse,
  );

  static final UserMessage wavCleanupRecordingPaused = UserMessage(
    key: 'wavCleanupStateRecordingPaused',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateRecordingPaused,
  );

  static final UserMessage wavCleanupReceivingRecording = UserMessage(
    key: 'wavCleanupStateReceivingRecording',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateReceivingRecording,
  );

  static final UserMessage wavCleanupStartingRecording = UserMessage(
    key: 'wavCleanupStateStartingRecording',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateStartingRecording,
  );

  static final UserMessage wavCleanupDeviceRecording = UserMessage(
    key: 'wavCleanupStateDeviceRecording',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateDeviceRecording,
  );

  static final UserMessage wavCleanupPreparingPlayback = UserMessage(
    key: 'wavCleanupStatePreparingPlayback',
    includesAction: true,
    build: (l, _) => l.wavCleanupStatePreparingPlayback,
  );

  static final UserMessage wavCleanupSavingRecording = UserMessage(
    key: 'wavCleanupStateSavingRecording',
    includesAction: true,
    build: (l, _) => l.wavCleanupStateSavingRecording,
  );

  static final UserMessage wavCleanupTranscriptUnreadable = UserMessage(
    key: 'errorWavCleanupTranscriptUnreadable',
    build: (l, _) => l.errorWavCleanupTranscriptUnreadable,
  );

  static final UserMessage wavCleanupTranscriptSaveFailed = UserMessage(
    key: 'errorWavCleanupTranscriptSaveFailed',
    build: (l, _) => l.errorWavCleanupTranscriptSaveFailed,
  );

  // Status and progress messages used by controller and service layers.

  static final UserMessage autoConnectingBound = UserMessage(
    key: 'statusAutoConnectingBound',
    build: (l, _) => l.statusAutoConnectingBound,
  );

  static final UserMessage autoJoinHotspotFailed = UserMessage(
    key: 'statusAutoJoinHotspotFailed',
    build: (l, _) => l.statusAutoJoinHotspotFailed,
  );

  /// Bound-device reconnect countdown. [reasonKey] is either the reason's ARB
  /// key (`statusReasonDeviceNotFound` or `statusReasonScanStartFailed`) or an
  /// already-localized reason string; known keys are re-rendered in the active
  /// locale.
  static UserMessage autoRetry(String reasonKey, int seconds) => UserMessage(
    key: 'statusAutoRetry',
    args: <String, Object>{'reason': reasonKey, 'seconds': seconds},
    build: (l, args) => l.statusAutoRetry(
      _retryReasonText(l, args['reason'] as String),
      args['seconds'] as int,
    ),
  );

  static String _retryReasonText(AppLocalizations l, String reason) =>
      switch (reason) {
        'statusReasonDeviceNotFound' => l.statusReasonDeviceNotFound,
        'statusReasonScanStartFailed' => l.statusReasonScanStartFailed,
        _ => reason,
      };

  static final UserMessage autoStartCancelled = UserMessage(
    key: 'homeAutoStartCancelled',
    build: (l, _) => l.homeAutoStartCancelled,
  );

  static final UserMessage autoStartTimedOut = UserMessage(
    key: 'statusAutoStartCancelled',
    build: (l, _) => l.statusAutoStartCancelled,
  );

  static UserMessage autoTransfer(int completed, int total, String title) =>
      UserMessage(
        key: 'statusAutoTransfer',
        args: <String, Object>{
          'completed': completed,
          'total': total,
          'title': title,
        },
        build: (l, args) => l.statusAutoTransfer(
          args['completed'] as int,
          args['total'] as int,
          args['title'] as String,
        ),
      );

  static UserMessage autoTransferDone(int count) => UserMessage(
    key: 'statusAutoTransferDone',
    args: <String, Object>{'count': count},
    build: (l, args) => l.statusAutoTransferDone(args['count'] as int),
  );

  static final UserMessage autoTransferIncomplete = UserMessage(
    key: 'statusAutoTransferIncomplete',
    build: (l, _) => l.statusAutoTransferIncomplete,
  );

  static UserMessage autoTransferProgress(
    int completed,
    int total,
    int percent,
    String received,
    String expected,
    String title,
  ) => UserMessage(
    key: 'statusAutoTransferProgress',
    args: <String, Object>{
      'completed': completed,
      'total': total,
      'percent': percent,
      'received': received,
      'expected': expected,
      'title': title,
    },
    build: (l, args) => l.statusAutoTransferProgress(
      args['completed'] as int,
      args['total'] as int,
      args['percent'] as int,
      args['received'] as String,
      args['expected'] as String,
      args['title'] as String,
    ),
  );

  static UserMessage autoTransferUnknownSize(
    int completed,
    int total,
    String received,
    String title,
  ) => UserMessage(
    key: 'statusAutoTransferUnknownSize',
    args: <String, Object>{
      'completed': completed,
      'total': total,
      'received': received,
      'title': title,
    },
    build: (l, args) => l.statusAutoTransferUnknownSize(
      args['completed'] as int,
      args['total'] as int,
      args['received'] as String,
      args['title'] as String,
    ),
  );

  static final UserMessage batchDownloadPreparing = UserMessage(
    key: 'libraryBatchPreparing',
    build: (l, _) => l.libraryBatchPreparing,
  );

  static final UserMessage batchDownloadStopped = UserMessage(
    key: 'statusBatchDownloadStopped',
    statusKind: StatusKind.batchOutcome,
    build: (l, _) => l.statusBatchDownloadStopped,
  );

  static UserMessage batchDownloaded(int count) => UserMessage(
    key: 'statusBatchDownloaded',
    args: <String, Object>{'count': count},
    statusKind: StatusKind.batchOutcome,
    build: (l, args) => l.statusBatchDownloaded(args['count'] as int),
  );

  static UserMessage batchDownloadedPartial(int downloaded, int pending) =>
      UserMessage(
        key: 'statusBatchDownloadedPartial',
        args: <String, Object>{'downloaded': downloaded, 'pending': pending},
        statusKind: StatusKind.batchOutcome,
        build: (l, args) => l.statusBatchDownloadedPartial(
          args['downloaded'] as int,
          args['pending'] as int,
        ),
      );

  static UserMessage batchDownloading(int index, int total, String label) =>
      UserMessage(
        key: 'libraryBatchDownloading',
        args: <String, Object>{'index': index, 'total': total, 'label': label},
        build: (l, args) => l.libraryBatchDownloading(
          args['index'] as int,
          args['total'] as int,
          args['label'] as String,
        ),
      );

  static final UserMessage bindConfirmFailed = UserMessage(
    key: 'statusBindConfirmFailed',
    build: (l, _) => l.statusBindConfirmFailed,
  );

  static final UserMessage bindConfirmUnconfirmed = UserMessage(
    key: 'statusBindConfirmUnconfirmed',
    build: (l, _) => l.statusBindConfirmUnconfirmed,
  );

  static final UserMessage bindFailed = UserMessage(
    key: 'statusBindFailed',
    build: (l, _) => l.statusBindFailed,
  );

  static final UserMessage bindUnconfirmed = UserMessage(
    key: 'statusBindUnconfirmed',
    build: (l, _) => l.statusBindUnconfirmed,
  );

  static final UserMessage bound = UserMessage(
    key: 'deviceBound',
    build: (l, _) => l.deviceBound,
  );

  static final UserMessage cannotPlay = UserMessage(
    key: 'statusCannotPlay',
    build: (l, _) => l.statusCannotPlay,
  );

  static final UserMessage charging = UserMessage(
    key: 'statusCharging',
    build: (l, _) => l.statusCharging,
  );

  static final UserMessage checkingBluetooth = UserMessage(
    key: 'statusCheckingBluetooth',
    build: (l, _) => l.statusCheckingBluetooth,
  );

  static final UserMessage checkingUnexported = UserMessage(
    key: 'statusCheckingUnexported',
    build: (l, _) => l.statusCheckingUnexported,
  );

  static final UserMessage clockSynced = UserMessage(
    key: 'statusClockSynced',
    build: (l, _) => l.statusClockSynced,
  );

  static UserMessage connectDeviceWifi(String ssid) => UserMessage(
    key: 'statusConnectDeviceWifi',
    args: <String, Object>{'ssid': ssid},
    build: (l, args) => l.statusConnectDeviceWifi(args['ssid'] as String),
  );

  static UserMessage connectWifiHotspot(String ssid) => UserMessage(
    key: 'statusConnectWifiHotspot',
    args: <String, Object>{'ssid': ssid},
    build: (l, args) => l.statusConnectWifiHotspot(args['ssid'] as String),
  );

  static UserMessage connectingTo(String name) => UserMessage(
    key: 'statusConnectingTo',
    args: <String, Object>{'name': name},
    build: (l, args) => l.statusConnectingTo(args['name'] as String),
  );

  static final UserMessage continuingExport = UserMessage(
    key: 'libraryContinuingExport',
    build: (l, _) => l.libraryContinuingExport,
  );

  static final UserMessage credentialsCopied = UserMessage(
    key: 'statusCredentialsCopied',
    build: (l, _) => l.statusCredentialsCopied,
  );

  static final UserMessage decryptFailedReconnect = UserMessage(
    key: 'statusDecryptFailedReconnect',
    includesAction: true,
    build: (l, _) => l.statusDecryptFailedReconnect,
  );

  static final UserMessage deleteFailed = UserMessage(
    key: 'statusDeleteFailed',
    build: (l, _) => l.statusDeleteFailed,
  );

  static final UserMessage deleteResultUnconfirmed = UserMessage(
    key: 'statusDeleteResultUnconfirmed',
    build: (l, _) => l.statusDeleteResultUnconfirmed,
  );

  static final UserMessage deleteUnavailable = UserMessage(
    key: 'statusDeleteUnavailable',
    build: (l, _) => l.statusDeleteUnavailable,
  );

  static final UserMessage deleteUnconfirmed = UserMessage(
    key: 'statusDeleteUnconfirmed',
    build: (l, _) => l.statusDeleteUnconfirmed,
  );

  static UserMessage deletedDeviceCount(int count) => UserMessage(
    key: 'libraryDeletedDeviceCount',
    args: <String, Object>{'count': count},
    statusKind: StatusKind.batchOutcome,
    build: (l, args) => l.libraryDeletedDeviceCount(args['count'] as int),
  );

  static UserMessage deletedLocal(int count) => UserMessage(
    key: 'statusDeletedLocal',
    args: <String, Object>{'count': count},
    statusKind: StatusKind.batchOutcome,
    build: (l, args) => l.statusDeletedLocal(args['count'] as int),
  );

  static UserMessage deletedWithFailures(int deleted, int failed) =>
      UserMessage(
        key: 'libraryDeletedWithFailures',
        args: <String, Object>{'deleted': deleted, 'failed': failed},
        statusKind: StatusKind.batchOutcome,
        build: (l, args) => l.libraryDeletedWithFailures(
          args['deleted'] as int,
          args['failed'] as int,
        ),
      );

  static final UserMessage deletingFiles = UserMessage(
    key: 'statusDeletingFiles',
    build: (l, _) => l.statusDeletingFiles,
  );

  static UserMessage deletingProgress(int index, int total) => UserMessage(
    key: 'statusDeletingProgress',
    args: <String, Object>{'index': index, 'total': total},
    build: (l, args) =>
        l.statusDeletingProgress(args['index'] as int, args['total'] as int),
  );

  static final UserMessage deviceAlreadyRecording = UserMessage(
    key: 'statusDeviceAlreadyRecording',
    build: (l, _) => l.statusDeviceAlreadyRecording,
  );

  static final UserMessage deviceIdleUnconfirmed = UserMessage(
    key: 'statusDeviceIdleUnconfirmed',
    build: (l, _) => l.statusDeviceIdleUnconfirmed,
  );

  static final UserMessage devicePrepareFailed = UserMessage(
    key: 'statusDevicePrepareFailed',
    build: (l, _) => l.statusDevicePrepareFailed,
  );

  static final UserMessage devicePrepareTimeout = UserMessage(
    key: 'statusDevicePrepareTimeout',
    includesAction: true,
    build: (l, _) => l.statusDevicePrepareTimeout,
  );

  static final UserMessage deviceReady = UserMessage(
    key: 'statusDeviceReady',
    build: (l, _) => l.statusDeviceReady,
  );

  static final UserMessage deviceRecordingDeleted = UserMessage(
    key: 'statusDeviceRecordingDeleted',
    build: (l, _) => l.statusDeviceRecordingDeleted,
  );

  static final UserMessage deviceRecordingUnknown = UserMessage(
    key: 'statusDeviceRecordingUnknown',
    build: (l, _) => l.statusDeviceRecordingUnknown,
  );

  static final UserMessage deviceResetDone = UserMessage(
    key: 'statusDeviceResetDone',
    build: (l, _) => l.statusDeviceResetDone,
  );

  static final UserMessage downloadCancelled = UserMessage(
    key: 'statusDownloadCancelled',
    build: (l, _) => l.statusDownloadCancelled,
  );

  static final UserMessage downloadFailedStatus = UserMessage(
    key: 'statusDownloadFailed',
    build: (l, _) => l.statusDownloadFailed,
  );

  static UserMessage downloadedFile(String title) => UserMessage(
    key: 'statusDownloadedFile',
    args: <String, Object>{'title': title},
    build: (l, args) => l.statusDownloadedFile(args['title'] as String),
  );

  static UserMessage downloadingFile(String title) => UserMessage(
    key: 'statusDownloadingFile',
    args: <String, Object>{'title': title},
    build: (l, args) => l.statusDownloadingFile(args['title'] as String),
  );

  static UserMessage downloadingProgress(
    int percent,
    String received,
    String expected,
    String title,
  ) => UserMessage(
    key: 'statusDownloadingProgress',
    args: <String, Object>{
      'percent': percent,
      'received': received,
      'expected': expected,
      'title': title,
    },
    build: (l, args) => l.statusDownloadingProgress(
      args['percent'] as int,
      args['received'] as String,
      args['expected'] as String,
      args['title'] as String,
    ),
  );

  static UserMessage downloadingUnknownSize(String received, String title) =>
      UserMessage(
        key: 'statusDownloadingUnknownSize',
        args: <String, Object>{'received': received, 'title': title},
        build: (l, args) => l.statusDownloadingUnknownSize(
          args['received'] as String,
          args['title'] as String,
        ),
      );

  static final UserMessage exportDoneNoFiles = UserMessage(
    key: 'statusExportDoneNoFiles',
    build: (l, _) => l.statusExportDoneNoFiles,
  );

  static final UserMessage exportFailed = UserMessage(
    key: 'statusExportFailed',
    build: (l, _) => l.statusExportFailed,
  );

  static UserMessage exportedFiles(int count) => UserMessage(
    key: 'statusExportedFiles',
    args: <String, Object>{'count': count},
    build: (l, args) => l.statusExportedFiles(args['count'] as int),
  );

  static UserMessage exportedFilesDecrypted(int count) => UserMessage(
    key: 'statusExportedFilesDecrypted',
    args: <String, Object>{'count': count},
    build: (l, args) => l.statusExportedFilesDecrypted(args['count'] as int),
  );

  static final UserMessage exportingRecording = UserMessage(
    key: 'statusExportingRecording',
    build: (l, _) => l.statusExportingRecording,
  );

  static final UserMessage exportsUpToDate = UserMessage(
    key: 'statusExportsUpToDate',
    build: (l, _) => l.statusExportsUpToDate,
  );

  static final UserMessage fileDeleted = UserMessage(
    key: 'statusFileDeleted',
    build: (l, _) => l.statusFileDeleted,
  );

  static final UserMessage fileListRejected = UserMessage(
    key: 'statusFileListRejected',
    build: (l, _) => l.statusFileListRejected,
  );

  static UserMessage listingFilesCount(int count) => UserMessage(
    key: 'statusListingFilesCount',
    args: <String, Object>{'count': count},
    statusKind: StatusKind.listingFiles,
    build: (l, args) => l.statusListingFilesCount(args['count'] as int),
  );

  static UserMessage liveRecordingSaved(String name, String size) =>
      UserMessage(
        key: 'statusLiveRecordingSaved',
        args: <String, Object>{'name': name, 'size': size},
        build: (l, args) => l.statusLiveRecordingSaved(
          args['name'] as String,
          args['size'] as String,
        ),
      );

  static final UserMessage liveWaitingForFile = UserMessage(
    key: 'statusLiveWaitingForFile',
    build: (l, _) => l.statusLiveWaitingForFile,
  );

  static UserMessage micBoxBattery(String mic, String box) => UserMessage(
    key: 'statusMicBoxBattery',
    args: <String, Object>{'mic': mic, 'box': box},
    build: (l, args) =>
        l.statusMicBoxBattery(args['mic'] as String, args['box'] as String),
  );

  static final UserMessage noActiveRecording = UserMessage(
    key: 'statusNoActiveRecording',
    build: (l, _) => l.statusNoActiveRecording,
  );

  static final UserMessage noPausedRecording = UserMessage(
    key: 'statusNoPausedRecording',
    build: (l, _) => l.statusNoPausedRecording,
  );

  static final UserMessage deviceTakeReadOnly = UserMessage(
    key: 'deviceTakeReadOnly',
    build: (l, _) => l.deviceTakeReadOnly,
  );

  static final UserMessage takeUnconfirmedReadOnly = UserMessage(
    key: 'takeUnconfirmedReadOnly',
    build: (l, _) => l.takeUnconfirmedReadOnly,
  );

  static final UserMessage notCharging = UserMessage(
    key: 'statusNotCharging',
    build: (l, _) => l.statusNotCharging,
  );

  static final UserMessage nothingToRename = UserMessage(
    key: 'libraryNothingToRename',
    build: (l, _) => l.libraryNothingToRename,
  );

  static final UserMessage openingDeviceWifi = UserMessage(
    key: 'statusOpeningDeviceWifi',
    build: (l, _) => l.statusOpeningDeviceWifi,
  );

  static final UserMessage paused = UserMessage(
    key: 'commonPaused',
    build: (l, _) => l.commonPaused,
  );

  static UserMessage playingNamed(String name) => UserMessage(
    key: 'statusPlayingNamed',
    args: <String, Object>{'name': name},
    statusKind: StatusKind.playing,
    build: (l, args) => l.statusPlayingNamed(args['name'] as String),
  );

  static final UserMessage preparingDownload = UserMessage(
    key: 'statusPreparingDownload',
    build: (l, _) => l.statusPreparingDownload,
  );

  static UserMessage preparingPlaybackNamed(String name) => UserMessage(
    key: 'statusPreparingPlaybackNamed',
    args: <String, Object>{'name': name},
    statusKind: StatusKind.preparingPlayback,
    build: (l, args) => l.statusPreparingPlaybackNamed(args['name'] as String),
  );

  static final UserMessage receivingRecording = UserMessage(
    key: 'statusReceivingRecording',
    build: (l, _) => l.statusReceivingRecording,
  );

  static UserMessage recordingCount(int count) => UserMessage(
    key: 'statusRecordingCount',
    args: <String, Object>{'count': count},
    build: (l, args) => l.statusRecordingCount(args['count'] as int),
  );

  static final UserMessage recordingSaving = UserMessage(
    key: 'statusRecordingSaving',
    build: (l, _) => l.statusRecordingSaving,
  );

  /// Renders a state label (for example [paused] or [recordingStopped]) with a
  /// localized duration suffix. The label is re-rendered in the active locale,
  /// and its key is part of the message identity so labels never compare equal.
  static UserMessage recordingStateWithDuration(
    UserMessage label,
    int durationSec,
  ) => UserMessage(
    key: 'statusStateWithDuration',
    args: <String, Object>{'label': label.key, 'durationSec': durationSec},
    build: (l, args) =>
        l.statusStateWithDuration(label.text(l), args['durationSec'] as int),
  );

  /// Convenience wrapper for the paused state with a duration suffix.
  static UserMessage pausedWithDuration(int durationSec) =>
      recordingStateWithDuration(paused, durationSec);

  /// Convenience wrapper for the stopped state with a duration suffix.
  static UserMessage recordingStoppedWithDuration(int durationSec) =>
      recordingStateWithDuration(recordingStopped, durationSec);

  static final UserMessage recordingStopped = UserMessage(
    key: 'statusRecordingStopped',
    build: (l, _) => l.statusRecordingStopped,
  );

  static UserMessage recordingsPageTimeout(int count, int page) => UserMessage(
    key: 'statusRecordingsPageTimeout',
    args: <String, Object>{'count': count, 'page': page},
    build: (l, args) => l.statusRecordingsPageTimeout(
      args['count'] as int,
      args['page'] as int,
    ),
  );

  static UserMessage renameFailed(int count) => UserMessage(
    key: 'statusRenameSummaryFailed',
    args: <String, Object>{'count': count},
    build: (l, args) => l.statusRenameSummaryFailed(args['count'] as int),
  );

  static UserMessage renameSummaryAll(int renamed, int unchanged, int failed) =>
      UserMessage(
        key: 'statusRenameSummaryAll',
        args: <String, Object>{
          'renamed': renamed,
          'unchanged': unchanged,
          'failed': failed,
        },
        build: (l, args) => l.statusRenameSummaryAll(
          args['renamed'] as int,
          args['unchanged'] as int,
          args['failed'] as int,
        ),
      );

  static UserMessage renameSummaryRenamedUnchanged(
    int renamed,
    int unchanged,
  ) => UserMessage(
    key: 'statusRenameSummaryRenamedUnchanged',
    args: <String, Object>{'renamed': renamed, 'unchanged': unchanged},
    build: (l, args) => l.statusRenameSummaryRenamedUnchanged(
      args['renamed'] as int,
      args['unchanged'] as int,
    ),
  );

  static UserMessage renameUnchanged(int count) => UserMessage(
    key: 'statusRenameSummaryUnchanged',
    args: <String, Object>{'count': count},
    build: (l, args) => l.statusRenameSummaryUnchanged(args['count'] as int),
  );

  static UserMessage renameUnchangedFailed(int unchanged, int failed) =>
      UserMessage(
        key: 'statusRenameSummaryUnchangedFailed',
        args: <String, Object>{'unchanged': unchanged, 'failed': failed},
        build: (l, args) => l.statusRenameSummaryUnchangedFailed(
          args['unchanged'] as int,
          args['failed'] as int,
        ),
      );

  static UserMessage renamedCount(int count) => UserMessage(
    key: 'libraryRenamedCount',
    args: <String, Object>{'count': count},
    build: (l, args) => l.libraryRenamedCount(args['count'] as int),
  );

  static UserMessage renamedTo(String name) => UserMessage(
    key: 'statusRenamedTo',
    args: <String, Object>{'name': name},
    build: (l, args) => l.statusRenamedTo(args['name'] as String),
  );

  static UserMessage renamedWithFailures(int renamed, int failed) =>
      UserMessage(
        key: 'libraryRenamedWithFailures',
        args: <String, Object>{'renamed': renamed, 'failed': failed},
        build: (l, args) => l.libraryRenamedWithFailures(
          args['renamed'] as int,
          args['failed'] as int,
        ),
      );

  static UserMessage restoringConnection(String name) => UserMessage(
    key: 'statusRestoringConnection',
    args: <String, Object>{'name': name},
    build: (l, args) => l.statusRestoringConnection(args['name'] as String),
  );

  static final UserMessage retryReasonDeviceNotFound = UserMessage(
    key: 'statusReasonDeviceNotFound',
    build: (l, _) => l.statusReasonDeviceNotFound,
  );

  static final UserMessage retryReasonScanStartFailed = UserMessage(
    key: 'statusReasonScanStartFailed',
    build: (l, _) => l.statusReasonScanStartFailed,
  );

  static UserMessage savedCopies(int audios, int transcripts) => UserMessage(
    key: 'statusSavedCopies',
    args: <String, Object>{'audios': audios, 'transcripts': transcripts},
    build: (l, args) =>
        l.statusSavedCopies(args['audios'] as int, args['transcripts'] as int),
  );

  static UserMessage savedCopiesWithFailures(int audios, int failed) =>
      UserMessage(
        key: 'statusSavedCopiesWithFailures',
        args: <String, Object>{'audios': audios, 'failed': failed},
        build: (l, args) => l.statusSavedCopiesWithFailures(
          args['audios'] as int,
          args['failed'] as int,
        ),
      );

  static final UserMessage savingPreviousTake = UserMessage(
    key: 'statusSavingPreviousTake',
    build: (l, _) => l.statusSavingPreviousTake,
  );

  static UserMessage scanAdsSeen(int count) => UserMessage(
    key: 'scanAdsSeen',
    args: <String, Object>{'count': count},
    build: (l, args) => l.scanAdsSeen(args['count'] as int),
  );

  static final UserMessage scanningSoundcore = UserMessage(
    key: 'statusScanningSoundcore',
    build: (l, _) => l.statusScanningSoundcore,
  );

  static final UserMessage selectedHaveLocalCopy = UserMessage(
    key: 'statusSelectedHaveLocalCopy',
    build: (l, _) => l.statusSelectedHaveLocalCopy,
  );

  static UserMessage shortcutConnecting(String name) => UserMessage(
    key: 'statusShortcutConnecting',
    args: <String, Object>{'name': name},
    build: (l, args) => l.statusShortcutConnecting(args['name'] as String),
  );

  static final UserMessage shortcutNotStarted = UserMessage(
    key: 'statusShortcutNotStarted',
    build: (l, _) => l.statusShortcutNotStarted,
  );

  static final UserMessage shortcutPreparingConnection = UserMessage(
    key: 'statusShortcutPreparingConnection',
    build: (l, _) => l.statusShortcutPreparingConnection,
  );

  static final UserMessage shortcutStarting = UserMessage(
    key: 'statusShortcutStarting',
    build: (l, _) => l.statusShortcutStarting,
  );

  static final UserMessage unbindFailed = UserMessage(
    key: 'statusUnbindFailed',
    build: (l, _) => l.statusUnbindFailed,
  );

  static final UserMessage unbindUnconfirmed = UserMessage(
    key: 'statusUnbindUnconfirmed',
    build: (l, _) => l.statusUnbindUnconfirmed,
  );

  static final UserMessage unbound = UserMessage(
    key: 'statusUnbound',
    build: (l, _) => l.statusUnbound,
  );

  static final UserMessage waitingForRecordingStart = UserMessage(
    key: 'statusWaitingForRecordingStart',
    build: (l, _) => l.statusWaitingForRecordingStart,
  );

  static UserMessage wavCleanupPartialKept(int deleted, int kept) =>
      UserMessage(
        key: 'statusWavCleanupPartialKept',
        args: <String, Object>{'deleted': deleted, 'kept': kept},
        build: (l, args) => l.statusWavCleanupPartialKept(
          args['deleted'] as int,
          args['kept'] as int,
        ),
      );

  static UserMessage wavCleanupSuccess(int count, String size) => UserMessage(
    key: 'wavCleanupOutcomeSuccess',
    args: <String, Object>{'count': count, 'size': size},
    build: (l, args) => l.wavCleanupOutcomeSuccess(
      args['count'] as int,
      args['size'] as String,
    ),
  );

  static UserMessage wavExported(String name) => UserMessage(
    key: 'detailWavExported',
    args: <String, Object>{'name': name},
    build: (l, args) => l.detailWavExported(args['name'] as String),
  );

  static final UserMessage wifiTransferDecrypting = UserMessage(
    key: 'statusWifiTransferDecrypting',
    build: (l, _) => l.statusWifiTransferDecrypting,
  );

  static final UserMessage wifiTransferring = UserMessage(
    key: 'statusWifiTransferring',
    build: (l, _) => l.statusWifiTransferring,
  );
}
