// ignore_for_file: deprecated_member_use

// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

  @override
  String get settingsLanguageTitle => '语言 / Language';

  @override
  String get settingsLanguageSubtitle =>
      '“Follow system” uses your macOS preferred languages.';

  @override
  String get settingsLanguageSystem => 'Follow system';

  @override
  String get settingsLanguageZh => '简体中文';

  @override
  String get settingsLanguageEn => 'English';

  @override
  String get statusAppExiting => 'App is exiting';

  @override
  String errorSaveFailed(String error) {
    return 'Save failed: $error';
  }

  @override
  String get commonCancel => 'Cancel';

  @override
  String get menuStateConnecting => 'Connecting…';

  @override
  String get menuStateTakeUnknown => 'Take unconfirmed';

  @override
  String get menuStateDisconnected => 'Not connected';

  @override
  String get menuStateConnected => 'Connected';

  @override
  String get menuBusyPleaseWait => 'Please wait';

  @override
  String get menuStartRecording => 'Start recording';

  @override
  String get menuPauseRecording => 'Pause recording';

  @override
  String get menuResumeRecording => 'Resume recording';

  @override
  String get menuStopRecording => 'End recording';

  @override
  String get menuCancelQueuedStart => 'Cancel auto-start';

  @override
  String get menuDisconnectDevice => 'Disconnect';

  @override
  String get menuBindDevice => 'Bind device';

  @override
  String get menuUnbindDevice => 'Unbind device…';

  @override
  String get menuConnectDevice => 'Connect device';

  @override
  String get menuConnectMenuTitle => 'Connect';

  @override
  String menuConnectNamed(String name) {
    return 'Connect to $name';
  }

  @override
  String menuBoundSuffix(String name) {
    return '$name (bound)';
  }

  @override
  String get menuScanNearby => 'Scan for devices';

  @override
  String get menuStopScan => 'Stop scanning';

  @override
  String get menuShowMainWindow => 'Show main window';

  @override
  String get menuOpenWorkbench => 'Open workbench';

  @override
  String get menuMore => 'More…';

  @override
  String get menuQuitApp => 'Quit D3200 Bridge';

  @override
  String get menuAudioProfileMenuTitle => 'Sound field';

  @override
  String get menuSoundFieldLabel => 'Sound';

  @override
  String get menuProfileFar => 'Distant';

  @override
  String get menuProfileShirt => 'Collar';

  @override
  String get menuProfileClose => 'Close';

  @override
  String get menuProfileOff => 'Original';

  @override
  String menuStateRowPrefix(String value) {
    return 'State: $value';
  }

  @override
  String menuDeviceRowPrefix(String value) {
    return 'Device: $value';
  }

  @override
  String menuMicBatteryPrefix(String value) {
    return 'Mic battery: $value';
  }

  @override
  String menuBoxBatteryPrefix(String value) {
    return 'Case battery: $value';
  }

  @override
  String menuMicBatteryTooltip(String value) {
    return 'Mic battery $value';
  }

  @override
  String menuBoxBatteryTooltip(String value) {
    return 'Case battery $value';
  }

  @override
  String menuMicBatteryShort(String value) {
    return 'Mic $value';
  }

  @override
  String menuBoxBatteryShort(String value) {
    return 'Case $value';
  }

  @override
  String get menuBatteryReading => 'Reading…';

  @override
  String get menuBatteryChargingSuffix => ' (charging)';

  @override
  String get menuBatteryChargingShort => ' charging';

  @override
  String get menuSetDefaultInput => 'Set as default';

  @override
  String get menuDefaultInput => 'Default input';

  @override
  String get menuDefaultInputIsDefault => 'Is default';

  @override
  String get menuDefaultInputNotDefault => 'Not default';

  @override
  String get menuDefaultInputUnknown => 'Unknown';

  @override
  String get menuRowUnavailableSuffix => ' (unavailable)';

  @override
  String get menuRecentAlerts => 'Recent alerts';

  @override
  String get menuBadgeUnread => 'Unread alerts';

  @override
  String menuAxDevice(String name) {
    return 'Device $name';
  }

  @override
  String get menuAxListSeparator => ', ';

  @override
  String menuAxError(String text) {
    return 'Error: $text. Open the workbench for details';
  }

  @override
  String get menuUnbindTitle => 'Unbind this device?';

  @override
  String get menuUnbindBody1 =>
      'Unbind sends the same command as Feishu (payload 00).';

  @override
  String get menuUnbindBody2 =>
      'Unbinding does not delete recordings or reset the device.';

  @override
  String get menuUnbindBody3 => 'The device disconnects once it succeeds.';

  @override
  String get menuUnbindBody4 =>
      'Only this Mac’s pairing record is removed; recordings on the device are kept.';

  @override
  String get menuUnbind => 'Unbind';

  @override
  String get loginItemRequiresApproval =>
      'Registered. Allow this app in System Settings → General → Login Items.';

  @override
  String get loginItemNotInApplications =>
      'Move the app to the Applications folder before turning on Launch at login.';

  @override
  String get loginItemInvalidSignature =>
      'This build is ad-hoc signed, so the system refused to register the login item. Add this app manually in System Settings → General → Login Items.';

  @override
  String loginItemOperationFailed(String error) {
    return 'Login item operation failed: $error';
  }

  @override
  String get loginItemUnavailable =>
      'Automatic login item setup is not available in this environment.';

  @override
  String get loginItemOnlyOnMacos => 'Login items are only available on macOS.';

  @override
  String get loginItemChannelUnavailable =>
      'This build does not provide login item control. Add this app manually in System Settings → General → Login Items.';

  @override
  String get loginItemStatusUnavailable => 'Login item status is unavailable.';

  @override
  String loginItemPlatformErrorWithMessage(String message, String code) {
    return '$message ($code)';
  }

  @override
  String loginItemPlatformError(String code) {
    return 'Login item operation failed ($code)';
  }

  @override
  String get loginItemPlatformErrorGeneric => 'Login item operation failed';

  @override
  String get statusPreparingDevice => 'Preparing device…';

  @override
  String get statusPlaying => 'Playing';

  @override
  String statusPlayingAt(String sec) {
    return 'Playing · ${sec}s';
  }

  @override
  String get statusPreparingPlayback => 'Preparing playback…';

  @override
  String get statusListingFiles => 'Loading recordings…';

  @override
  String get statusRecording => 'Recording';

  @override
  String statusRecordingFile(int fileId) {
    return 'Recording · file $fileId';
  }

  @override
  String get statusSaved => 'Saved';

  @override
  String get statusExportCancelled => 'Export cancelled';

  @override
  String get errorExportWavFailed => 'Couldn’t export WAV. Try again.';

  @override
  String get errorPreparePlaybackFailed =>
      'Couldn’t prepare playback. The recording was kept. Try again.';

  @override
  String get errorDeviceNoResponse => 'Device isn’t responding. Reconnect.';

  @override
  String get errorDeviceSerialMismatch =>
      'Device serial number does not match the saved unit. Disconnected. Confirm this is your own recorder and try again.';

  @override
  String transcriptDefaultSpeaker(String id) {
    return 'Speaker $id';
  }

  @override
  String get statusStartingRecording => 'Starting recording…';

  @override
  String get statusGettingDeviceInfo => 'Getting device info…';

  @override
  String get statusSyncingClock => 'Syncing clock…';

  @override
  String get statusPausingRecording => 'Pausing recording…';

  @override
  String get statusResumingRecording => 'Resuming recording…';

  @override
  String get statusStoppingRecording => 'Ending recording…';

  @override
  String get statusBinding => 'Binding…';

  @override
  String get statusUnbinding => 'Unbinding…';

  @override
  String get statusFactoryReset => 'Resetting device…';

  @override
  String get statusEnablingFindMy => 'Turning on Find My…';

  @override
  String get statusDisablingFindMy => 'Turning off Find My…';

  @override
  String get statusLoginItemEnabled => 'Launch at login enabled';

  @override
  String get statusLoginItemDisabled => 'Launch at login disabled';

  @override
  String get errorLoginItemBusy =>
      'Login item status is updating. Please wait.';

  @override
  String get errorLoginItemStatusUnread =>
      'Login item status hasn’t loaded yet. Try again shortly.';

  @override
  String get errorLoginItemUnsupported =>
      'Automatic login item setup isn’t available in this environment.';

  @override
  String get errorLoginItemStatusError =>
      'Login item status is unavailable. Try again.';

  @override
  String get errorLoginItemSetFailed => 'Couldn’t update the login item.';

  @override
  String get errorLoginItemNotEffective =>
      'The login item didn’t take effect. Allow this app in System Settings → General → Login Items.';

  @override
  String get errorLoginItemStillEnabled =>
      'The login item is still on. Turn it off in System Settings → General → Login Items.';

  @override
  String errorLoginItemReadFailed(String error) {
    return 'Couldn’t read login item status: $error';
  }

  @override
  String get commonClose => 'Close';

  @override
  String get commonDetails => 'Details';

  @override
  String get commonResume => 'Resume';

  @override
  String get commonPaused => 'Paused';

  @override
  String get commonSaving => 'Saving';

  @override
  String get commonScan => 'Scan';

  @override
  String get commonScanning => 'Scanning';

  @override
  String get commonConnecting => 'Connecting';

  @override
  String get commonLastConnected => 'Last connected';

  @override
  String get commonNoDeviceConnected => 'No device connected';

  @override
  String get commonRecordingTitle => 'Recording';

  @override
  String get commonBattery => 'Battery';

  @override
  String get commonBatteryUnknown => 'Battery unknown';

  @override
  String get commonCharging => 'Charging';

  @override
  String commonBatteryChargingLabel(String percent) {
    return '$percent, charging';
  }

  @override
  String get commonPausePlayback => 'Pause playback';

  @override
  String get commonResumePlayback => 'Resume playback';

  @override
  String get navHome => 'Home';

  @override
  String get navDevice => 'Device';

  @override
  String get navSettings => 'Settings';

  @override
  String get navBrand => 'Recorder';

  @override
  String get shellClosePlayer => 'Close player';

  @override
  String get homeWorkbenchTitle => 'Library';

  @override
  String get homeAutoDeleteNoticeTitle =>
      'Clean up device recordings after use (enabled)';

  @override
  String get homeAutoDeleteNoticeSummary =>
      'Deletes only recordings this app started and ended normally with a complete local copy; others are kept.';

  @override
  String get homeAutoDeleteNoticeMessage =>
      'This setting already existed; this update adds no new deletion behavior. A recording on the device is deleted only when this app started and ended it normally and the Mac local copy passes full verification.\nRecordings started with the device button, paused, or interrupted by a disconnect are always kept; the Mac copy and transcript are always kept.\nYou can turn this off in Settings → Recording storage and retention; after you dismiss this card, it won’t show again.';

  @override
  String homeNotificationBannerSemantics(
    String title,
    String body,
    String time,
  ) {
    return '$title. $body. $time';
  }

  @override
  String get homeNotificationCloseTooltip => 'Dismiss alert';

  @override
  String homeRecordingElapsedOpen(String elapsed) {
    return 'Recording $elapsed · Open';
  }

  @override
  String get homeScanningNearby => 'Scanning for nearby devices…';

  @override
  String get homeScanToFindDevice => 'Tap “Scan” to find soundcore Work';

  @override
  String get homeAutoStartCancelled => 'Auto-start cancelled';

  @override
  String get homeQueuedStartPending => 'Saving previous: auto-start queued';

  @override
  String get homeBridgeNoticeFallback => 'Check the bridge log and try again.';

  @override
  String get homeDefaultInputHint =>
      'Typeless follows the system default input when set to Auto-detect.';

  @override
  String homeDefaultInputHintCurrent(String name) {
    return 'Current: $name. Typeless follows the system default input when set to Auto-detect.';
  }

  @override
  String get homeDefaultInputNoticeTitle =>
      'Default input isn’t soundcore Work';

  @override
  String get homeDetailEmptyTitle => 'No recording to preview';

  @override
  String get homeDetailEmptyBody =>
      'Record with “Start recording” or download from “On device” to preview it here.';

  @override
  String get homePaneHandleLabel => 'Resize library pane';

  @override
  String get homePaneHandleHint => 'Drag left or right, or use the arrow keys.';

  @override
  String get homePaneHandleTooltip =>
      'Drag to resize the library. Use the arrow keys to adjust.';

  @override
  String get recordingTranscriptTitle => 'Transcript';

  @override
  String get recordingSavingTake => 'Saving recording';

  @override
  String get recordingBarLiveOpen => 'Recording · Open';

  @override
  String get recordingBarPausedOpen => 'Recording paused · Open';

  @override
  String get recordingBarUnknownOpen => 'Take unconfirmed · Open';

  @override
  String get recordingBarSavingOpen => 'Saving · Open';

  @override
  String get recordingBarOpen => 'Open recording';

  @override
  String get recordingRowNotDecrypted => 'Not decrypted, can’t play';

  @override
  String get recordingRowHasTranscript => 'Has transcript';

  @override
  String get recordingDeviceDeletePendingConfirmed =>
      'Local live copy complete · Device file pending deletion';

  @override
  String get recordingDeviceDeletePending => 'Device file pending deletion';

  @override
  String get recordingDeviceDeleteDeletedConfirmed =>
      'Local copy confirmed · Device file deleted';

  @override
  String get recordingDeviceDeleteDeleted => 'Device file deleted';

  @override
  String get recordingDeviceDeleteUnknown =>
      'Deletion status unknown · Device recording may remain';

  @override
  String get recordingDeviceDeleteKeptLocalIncomplete =>
      'Local copy unconfirmed · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptManifestMismatch =>
      'Local copy confirmed · Device file differs, kept';

  @override
  String get recordingDeviceDeleteKeptManifestStale =>
      'Device file changed after recording ended · Kept';

  @override
  String get recordingDeviceDeleteKeptPausedTake =>
      'This recording included a pause · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptInterruptedTake =>
      'Connection dropped during recording · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptDeviceKeyTake =>
      'Not ended by the app · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptAutoDeleteDisabled =>
      'Auto-cleanup off · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptAckRejected =>
      'Device rejected the delete request · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptStillPresent =>
      'Recording still on device · You can retry deletion';

  @override
  String get recordingDeviceDeleteKeptSupersededByNewTake =>
      'A new recording started · Previous device recording kept';

  @override
  String get recordingDeviceDeleteKeptFileIdReused =>
      'Device file ID changed · Device recording kept';

  @override
  String get recordingDeviceDeleteKeptLocalConfirmed =>
      'Local copy confirmed · Device recording kept';

  @override
  String get recordingDeviceDeleteKept => 'Device recording kept';

  @override
  String get recordingEmptyHintLive => 'This recording has no transcript yet.';

  @override
  String get recordingEmptyHintLiveTranscribing =>
      'Listening and transcribing live. Text appears after a pause.';

  @override
  String get recordingEmptyHintLiveLoadingModel =>
      'Loading the local speech model…';

  @override
  String get recordingEmptyHintFinalizing =>
      'You can play it after it’s saved.';

  @override
  String get recordingEmptyHintUnknown =>
      'You can play it once the recording is confirmed.';

  @override
  String get recordingEmptyHintDownload => 'Download the recording to play it.';

  @override
  String get recordingEmptyHintNone => 'This recording has no transcript.';

  @override
  String get libraryTabLocal => 'Local';

  @override
  String libraryTabLocalCount(int count) {
    return 'Local ($count)';
  }

  @override
  String get libraryTabDevice => 'On device';

  @override
  String libraryTabDeviceCount(int count) {
    return 'On device ($count)';
  }

  @override
  String librarySelectedCount(int count) {
    return 'Selected: $count';
  }

  @override
  String librarySelectedCountShort(int count) {
    return '$count selected';
  }

  @override
  String get librarySelectAll => 'Select all';

  @override
  String get libraryClearSelection => 'Clear';

  @override
  String get libraryBleDownloadOneByOne =>
      'Download one by one over Bluetooth…';

  @override
  String get libraryRename => 'Rename';

  @override
  String get libraryDeleting => 'Deleting…';

  @override
  String get libraryDeleteSelected => 'Delete selected';

  @override
  String get libraryCancelSelection => 'Cancel selection';

  @override
  String get libraryBatchStopping => 'Stopping batch download…';

  @override
  String get libraryBatchPreparing => 'Preparing batch download…';

  @override
  String get libraryBatchStoppingCurrentItem =>
      'Stopping… (stops after the current item)';

  @override
  String libraryBatchDownloading(int index, int total, String label) {
    return 'Downloading $index/$total… $label';
  }

  @override
  String get libraryStop => 'Stop';

  @override
  String libraryHiddenSelectionHint(int count) {
    return 'Hidden by the current search: $count selected (still included)';
  }

  @override
  String get libraryRetry => 'Retry';

  @override
  String libraryStorageDevice(String device) {
    return 'Device storage $device';
  }

  @override
  String libraryStorageLocal(String local) {
    return 'Local $local';
  }

  @override
  String libraryStorageSummaryCompact(String device, String local) {
    return 'Device storage $device · Local $local';
  }

  @override
  String libraryStorageSummaryCompactPending(
    String device,
    String local,
    String pending,
  ) {
    return 'Device storage $device · Local $local · $pending';
  }

  @override
  String get libraryAutoDeleteEnabled =>
      'Clean up device recordings after use: On';

  @override
  String get libraryAutoDeleteDisabled =>
      'Clean up device recordings after use: Off';

  @override
  String get librarySortNewest => 'Newest first';

  @override
  String get librarySortOldest => 'Oldest first';

  @override
  String get librarySortName => 'Name';

  @override
  String get librarySortDuration => 'Duration';

  @override
  String get librarySortStatusNewest => 'By time · newest first';

  @override
  String get librarySortStatusOldest => 'By time · oldest first';

  @override
  String get librarySortStatusName => 'By name';

  @override
  String get librarySortStatusDuration => 'By duration';

  @override
  String get librarySortTooltip => 'Sort';

  @override
  String librarySortTooltipWithStatus(String status) {
    return 'Sort: $status';
  }

  @override
  String get libraryDone => 'Done';

  @override
  String get librarySelect => 'Select';

  @override
  String get libraryClearSearch => 'Clear search';

  @override
  String get libraryPlay => 'Play';

  @override
  String get libraryRenameMenu => 'Rename…';

  @override
  String get libraryCancelTranscribe => 'Cancel transcription';

  @override
  String get libraryRetranscribe => 'Transcribe again';

  @override
  String get libraryTranscribe => 'Transcribe';

  @override
  String get libraryEncryptedCannotTranscribe =>
      'Encrypted and not decrypted; can’t transcribe';

  @override
  String get libraryRevealInFinder => 'Show in Finder';

  @override
  String get libraryShareMenu => 'Share…';

  @override
  String get libraryDeleteMenu => 'Delete…';

  @override
  String libraryRowSemantics(String title, String detail) {
    return '$title, $detail';
  }

  @override
  String libraryRowSemanticsExtra(String title, String detail, String extra) {
    return '$title, $detail, $extra';
  }

  @override
  String libraryRowSemanticsStatusDate(
    String title,
    String duration,
    String status,
    String date,
  ) {
    return '$title, $duration, $status, $date';
  }

  @override
  String get libraryActionMenu => 'Actions menu';

  @override
  String get libraryCancellingTranscription => 'Cancelling transcription…';

  @override
  String get libraryPreparingTranscription => 'Preparing transcription…';

  @override
  String libraryTranscribingPercent(int percent) {
    return 'Transcribing $percent%';
  }

  @override
  String get libraryLockedSelectAfterSave =>
      'Available after the recording is saved';

  @override
  String get libraryRenameRecordingTitle => 'Rename recording';

  @override
  String get libraryRecordingNameLabel => 'Recording name';

  @override
  String get librarySave => 'Save';

  @override
  String get libraryDeviceRenameUnsupported =>
      'Device names come from the recording ID and can’t be renamed yet';

  @override
  String get libraryDownload => 'Download';

  @override
  String libraryDeviceRowSemanticsDownloaded(String title, String size) {
    return '$title, $size, Downloaded';
  }

  @override
  String libraryDeviceMetaDownloaded(String size) {
    return '$size · Downloaded';
  }

  @override
  String get libraryCancelDownload => 'Cancel download';

  @override
  String get libraryDownloaded => 'Downloaded';

  @override
  String get libraryDownloading => 'Downloading';

  @override
  String get libraryDownloadOverBluetooth => 'Download over Bluetooth';

  @override
  String get libraryDeletingDevice => 'Deleting';

  @override
  String get libraryDeleteOnDevice => 'Delete on device';

  @override
  String get libraryShareTitle => 'Save or share recording';

  @override
  String get libraryShareSubject => 'Recording export';

  @override
  String libraryShareFailedCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other:
          'Couldn’t share: $count files couldn’t be exported. Check the files and try again.',
      one: 'Couldn’t share: 1 file couldn’t be exported. Check the file and try again.',
    );
    return '$_temp0';
  }

  @override
  String get libraryShareMenuFailed =>
      'Couldn’t open the share menu. Try again.';

  @override
  String get libraryDeleteLocalSingleTitle => 'Delete this local recording?';

  @override
  String get libraryDeleteLocalBatchTitle => 'Delete selected recordings?';

  @override
  String get libraryDeleteLocalSingleBody =>
      'Permanently deletes this local recording, its transcript, speaker names, and translation; copies of the same recording (.wav/.opus/.ogg/.opus.bin) are deleted too. This can’t be undone.';

  @override
  String libraryDeleteLocalBatchBody(int count) {
    return 'Permanently deletes selected local recordings ($count), along with their transcripts, speaker names, and translations; copies of the same recording (.wav/.opus/.ogg/.opus.bin) are deleted too. This can’t be undone.';
  }

  @override
  String libraryDeleteLocalBatchBodyHidden(int count, int hiddenCount) {
    return 'Permanently deletes selected local recordings ($count), along with their transcripts, speaker names, and translations; copies of the same recording (.wav/.opus/.ogg/.opus.bin) are deleted too. This can’t be undone.\nHidden by the current search: $hiddenCount selected (still included).';
  }

  @override
  String get libraryDelete => 'Delete';

  @override
  String get libraryDeleteFailed => 'Delete failed. Try again.';

  @override
  String libraryDeletedCount(int count) {
    return 'Deleted recordings: $count';
  }

  @override
  String libraryDeletedWithFailures(int deleted, int failed) {
    return 'Deleted recordings: $deleted; failed: $failed';
  }

  @override
  String get libraryRenameFailedGeneric =>
      'Couldn’t rename. Check the name and try again.';

  @override
  String libraryRenamedCount(int count) {
    return 'Renamed recordings: $count';
  }

  @override
  String get libraryNothingToRename => 'Nothing to rename';

  @override
  String libraryRenamedWithFailures(int renamed, int failed) {
    return 'Renamed recordings: $renamed; failed: $failed';
  }

  @override
  String libraryRenameFailedCount(int count) {
    return 'Renames failed: $count';
  }

  @override
  String get librarySearchLocalHint => 'Search titles or transcripts';

  @override
  String get librarySavingLabel => 'Saving…';

  @override
  String get librarySaveSelected => 'Save selected';

  @override
  String get libraryLocalListStale =>
      'Couldn’t refresh the local list. It may be out of date.';

  @override
  String get libraryReloadingLocalList => 'Reloading local library…';

  @override
  String get libraryLoadingLocal => 'Loading local recordings…';

  @override
  String get libraryLocalLoadFailedTitle => 'Can’t load local recordings';

  @override
  String get libraryLocalLoadFailedBody =>
      'The local folder isn’t available right now. Try again.';

  @override
  String get libraryLocalEmptyTitle => 'No local recordings';

  @override
  String get libraryLocalEmptyBody =>
      'Start a recording on the device, or download existing recordings from “On device”.';

  @override
  String get libraryViewDeviceTab => 'View on-device files';

  @override
  String get libraryNoMatchesTitle => 'No matching recordings';

  @override
  String get libraryNoMatchesBody => 'Try another keyword or clear the search.';

  @override
  String get libraryRefreshBlockedExporting =>
      'Exporting or downloading. Refresh the device list when it finishes.';

  @override
  String get libraryDeleteDeviceBatchTitle => 'Delete device recordings?';

  @override
  String get libraryDeleteDeviceSingleTitle => 'Delete this device recording?';

  @override
  String libraryDeleteDeviceBatchBody(int count, int missingLocal, int local) {
    return 'This deletes device recordings: total $count; not saved locally and unrecoverable after deletion: $missingLocal; already saved locally and unaffected: $local.';
  }

  @override
  String libraryDeleteDeviceBatchBodyHidden(
    int count,
    int missingLocal,
    int local,
    int hiddenCount,
  ) {
    return 'This deletes device recordings: total $count; not saved locally and unrecoverable after deletion: $missingLocal; already saved locally and unaffected: $local.\nHidden by the current search: $hiddenCount selected (still included).';
  }

  @override
  String libraryDeletedDeviceCount(int count) {
    return 'Deleted device recordings: $count';
  }

  @override
  String get libraryRetryUnconfirmed => 'Retry unconfirmed';

  @override
  String get libraryAllSelectedHaveLocalCopy =>
      'All selected recordings already have complete local copies';

  @override
  String get libraryBleDownloadDialogTitle =>
      'Download one by one over Bluetooth';

  @override
  String libraryBleDownloadDialogBody(int count) {
    return 'Selected recordings ($count) will download one by one; keep the device connected. You can stop at any time and the current item will finish first.';
  }

  @override
  String get libraryStartDownload => 'Start download';

  @override
  String libraryBatchStoppedSummary(int downloaded) {
    return 'Batch download stopped. Downloaded: $downloaded';
  }

  @override
  String libraryBatchStoppedWithFailure(
    int downloaded,
    int failed,
    String reason,
  ) {
    return 'Batch download stopped. Downloaded: $downloaded; failed: $failed ($reason)';
  }

  @override
  String libraryBatchDownloadedCount(int downloaded) {
    return 'Downloaded: $downloaded';
  }

  @override
  String libraryBatchDownloadedSkipped(int downloaded, int skipped) {
    return 'Downloaded: $downloaded; already local: $skipped';
  }

  @override
  String libraryBatchDownloadedPending(int downloaded, int pending) {
    return 'Downloaded: $downloaded; unfinished: $pending';
  }

  @override
  String libraryBatchDownloadedSkippedPending(
    int downloaded,
    int skipped,
    int pending,
  ) {
    return 'Downloaded: $downloaded; already local: $skipped; unfinished: $pending';
  }

  @override
  String get libraryRetryUnfinished => 'Retry unfinished';

  @override
  String get libraryBlockedBatchDownloading => 'Batch download in progress';

  @override
  String get libraryBlockedTakeUnknown =>
      'Take unconfirmed. End the recording first.';

  @override
  String get libraryBlockedNoSelection => 'Select recordings first';

  @override
  String get libraryBlockedWaitForSave => 'Wait until the recording is saved';

  @override
  String get libraryBlockedNotConnected => 'Connect the device first';

  @override
  String get libraryBlockedTransferBusy =>
      'Wait for the current transfer to finish';

  @override
  String get libraryUnknownTakeBanner =>
      'Take unconfirmed: end the recording first, then confirm the device state before downloading or deleting device recordings.';

  @override
  String get libraryDownloadAllOverWifi => 'Download all over Wi-Fi';

  @override
  String get librarySearchDeviceHint => 'Search recordings';

  @override
  String get librarySelectedAlreadyDownloaded => 'All selected are downloaded';

  @override
  String get libraryDownloadSelected => 'Download selected';

  @override
  String get libraryDeviceSelectionBusyHint =>
      'Busy. Use “Done” in the search row to exit selection.';

  @override
  String get libraryDeviceListStale =>
      'Couldn’t refresh the device list. It may be out of date.';

  @override
  String get libraryReloadingDeviceList => 'Reloading device list…';

  @override
  String get libraryDeviceListRefreshBlocked =>
      'Exporting or downloading. Refresh the list when finished.';

  @override
  String get libraryDeviceDisconnectedBody =>
      'Scan for and connect to a nearby soundcore Work (D3200) to list on-device recordings.';

  @override
  String get libraryScanDevices => 'Scan for devices';

  @override
  String get libraryDeviceLoadFailedTitle => 'Can’t load recordings';

  @override
  String get libraryDeviceLoadFailedBody =>
      'Check the device connection and try again, or pull to refresh.';

  @override
  String get libraryDeviceEmptyTitle => 'No recordings on device';

  @override
  String get libraryDeviceEmptyBody =>
      'Pull down to refresh the recording list.';

  @override
  String get libraryRefresh => 'Refresh';

  @override
  String get libraryErrorDetailsTitle => 'Error details';

  @override
  String libraryExportSavedPaths(String savedNames) {
    return 'Saved to the app’s Documents/AnkerRecorder/exports folder\n$savedNames';
  }

  @override
  String libraryExportSavedPathsMore(String savedNames, int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files in total',
      one: '1 file in total',
    );
    return 'Saved to the app’s Documents/AnkerRecorder/exports folder\n$savedNames ($_temp0)';
  }

  @override
  String get libraryVerifyingIntegrity => 'Verifying file integrity…';

  @override
  String get libraryExportIncomplete => 'Export incomplete';

  @override
  String libraryFileProgress(int current, int total) {
    return 'File $current / $total';
  }

  @override
  String libraryFileProgressWithBytes(
    int current,
    int total,
    String received,
    String expected,
  ) {
    return 'File $current / $total · $received / $expected KB';
  }

  @override
  String get libraryPendingContinueFailed =>
      'Couldn’t resume the export: make sure the device is connected and nothing is recording or transferring.';

  @override
  String get libraryPendingManualContinueFailed =>
      'Couldn’t resume the export: join the device hotspot and try again.';

  @override
  String get libraryPendingDiscardFailed =>
      'Couldn’t discard the resume plan. Try again later.';

  @override
  String libraryCancelExportFailed(String error) {
    return 'Couldn’t cancel the export: $error';
  }

  @override
  String libraryPendingDiscardFailedWithDetail(String error) {
    return 'Couldn’t discard the resume plan: $error';
  }

  @override
  String get libraryContinueBlockedNotConnected =>
      'Connect the device before resuming the export';

  @override
  String get libraryContinueBlockedRecording =>
      'Resume the export after the recording is saved';

  @override
  String get libraryContinueBlockedTransfer =>
      'Resume the export after the current transfer finishes';

  @override
  String get libraryContinueBlockedExport =>
      'Resume after the current export finishes';

  @override
  String get libraryContinueBlockedDeviceBusy =>
      'The device is busy. Resume the export later.';

  @override
  String get libraryContinuingExport => 'Resuming export…';

  @override
  String get libraryPendingExportTitle => 'Last export didn’t finish';

  @override
  String get libraryPendingExportBody =>
      'Continue reopens the device hotspot and transfers the remaining files; Discard doesn’t delete files that were already exported.';

  @override
  String get libraryDiscardingPendingPlan => 'Discarding resume plan…';

  @override
  String get libraryCancellingExport => 'Cancelling export…';

  @override
  String get libraryPreparingResumeExport => 'Preparing to resume export…';

  @override
  String libraryPendingSsidValue(String ssid) {
    return 'SSID: $ssid';
  }

  @override
  String libraryPendingPasswordValue(String password) {
    return 'Password: $password';
  }

  @override
  String get libraryContinue => 'Continue';

  @override
  String get libraryDiscard => 'Discard';

  @override
  String wifiSheetSavedCount(int count) {
    return 'Saved files: $count';
  }

  @override
  String wifiSheetSavedCountBle(int count) {
    return 'Saved files: $count. Bluetooth disconnected, reconnecting…';
  }

  @override
  String get wifiSheetIosOpenSettingsHint =>
      'Return to Settings and tap Wi-Fi to join the hotspot';

  @override
  String wifiSheetJoinHintClipboard(String ssid, String password) {
    return 'Network name: $ssid\nPassword: $password\n(If you can’t find it in the list, join it manually with “Other…”; it may be a hidden network.)';
  }

  @override
  String get wifiSheetCopiedCredentials => 'Copied SSID and password';

  @override
  String get wifiSheetCopiedSsid => 'Copied SSID';

  @override
  String get wifiSheetCopiedPassword => 'Copied password';

  @override
  String get wifiSheetCopiedEndpoint => 'Copied endpoint';

  @override
  String get wifiSheetTitle => 'Wi-Fi export';

  @override
  String get wifiSheetTitleTransferring => 'Exporting…';

  @override
  String get wifiSheetStep1Title => 'Device hotspot responded (IP ready)';

  @override
  String get wifiSheetStep2Probing => 'Checking hotspot…';

  @override
  String get wifiSheetStep2Connected => 'Connected to device Wi-Fi';

  @override
  String get wifiSheetStep2Manual =>
      'Join the hotspot manually (may be hidden)';

  @override
  String get wifiSheetStep3TransferringFallback => 'Transferring files…';

  @override
  String get wifiSheetStep3Title => 'Transfer and save locally';

  @override
  String wifiSheetHotspotInfoCard(String ssid) {
    return 'SSID “$ssid” is the hotspot name sent by the recorder (same as Feishu: WiFi-timestamp).\nIt often isn’t listed because it’s usually a hidden network; join it manually via “Other…” in System Settings instead of looking in the “Other Networks” list.\nKeep the recorder powered on with the charging case open; the 2.4GHz hotspot takes a few seconds to be ready.';
  }

  @override
  String get wifiSheetPasswordLabel => 'Password';

  @override
  String get wifiSheetEndpointLabel => 'Endpoint';

  @override
  String get wifiSheetOpenWifiSettings => 'Open Wi-Fi Settings';

  @override
  String get wifiSheetCopyCredentials => 'Copy credentials';

  @override
  String get wifiSheetAutoDetectNote =>
      'Export starts automatically once the device hotspot is detected; if it isn’t, join the hotspot manually and tap the button below to continue. Detection only checks the local network and never occupies the device’s WebSocket port in advance.';

  @override
  String get wifiSheetAutoStartNotice =>
      'Device network detected. Starting export…';

  @override
  String get wifiSheetRejectedListSeparator => ', ';

  @override
  String get wifiSheetExportFailedNoFiles =>
      'Export incomplete. No usable local files.';

  @override
  String get wifiSheetExportingButton => 'Exporting…';

  @override
  String get wifiSheetStartExport => 'Start export';

  @override
  String get wifiSheetJoinedWifiContinue => 'I’ve joined Wi-Fi — Continue';

  @override
  String get wifiSheetCancelExport => 'Cancel export';

  @override
  String get wifiSheetCopySsidTooltip => 'Copy SSID';

  @override
  String get wifiSheetCopyPasswordTooltip => 'Copy password';

  @override
  String get wifiSheetCopyEndpointTooltip => 'Copy endpoint';

  @override
  String get libraryDeleteDeviceSingleHasLocalBody =>
      'A local copy is saved; deleting this recording from the device won’t affect the local file. This can’t be undone.';

  @override
  String get libraryDeleteDeviceSingleNoLocalBody =>
      'Not saved locally; it can’t be recovered after deletion.\nThis permanently deletes this recording from the device. This can’t be undone.';

  @override
  String get libraryDeletedDeviceSingle => 'Device recording deleted';

  @override
  String get libraryDeleteDeviceUnconfirmed =>
      'Delete unconfirmed. The device recording is still kept; try again later.';

  @override
  String get detailShareFailed => 'Couldn’t share. Try again.';

  @override
  String get detailSavedRecording => 'Recording saved';

  @override
  String get detailSavedRecordingWithTranscript =>
      'Recording and transcript saved';

  @override
  String get detailSaveFailed => 'Save failed. Try again.';

  @override
  String get detailSaveError => 'Couldn’t save. Try again.';

  @override
  String detailRenameFailedWithReason(String reason) {
    return 'Couldn’t rename: $reason';
  }

  @override
  String detailWavExported(String name) {
    return 'Exported $name';
  }

  @override
  String get detailTranscribeCancelled => 'Transcription cancelled';

  @override
  String get detailDeletedOne => 'Deleted 1 recording';

  @override
  String get detailSpeakerNames => 'Speaker names';

  @override
  String get detailRenameSpeakerTitle => 'Rename speaker';

  @override
  String get detailSpeakerNameRequired => 'Enter a speaker name';

  @override
  String get detailSpeakerSaveFailed => 'Couldn’t save the name. Try again.';

  @override
  String get detailShareTooltip => 'Share recording';

  @override
  String get detailMoreTooltip => 'More actions';

  @override
  String get detailMenuSave => 'Save recording';

  @override
  String get detailMenuExportWav => 'Export as WAV';

  @override
  String get detailOriginalLabel => 'Original';

  @override
  String get detailTranslationLabel => 'Translation';

  @override
  String get detailCopyTranslation => 'Copy translation';

  @override
  String get detailCopyOriginal => 'Copy original';

  @override
  String get detailCopiedTranslation => 'Translation copied';

  @override
  String get detailCopiedOriginal => 'Original copied';

  @override
  String get detailPause => 'Pause';

  @override
  String get detailEnd => 'End';

  @override
  String get detailInputLevel => 'Input level';

  @override
  String get detailInputFormat => '48 kHz · Mono';

  @override
  String detailSecondsAgo(int seconds) {
    return '${seconds}s ago';
  }

  @override
  String get detailNow => 'Now';

  @override
  String get detailCancelling => 'Cancelling…';

  @override
  String get detailEncryptedRawNotice =>
      'Encrypted and not decrypted, can’t play · download again on the device';

  @override
  String get detailFollowLatest => 'Latest';

  @override
  String get detailDownloading => 'Downloading…';

  @override
  String get detailDownloadRecording => 'Download recording';

  @override
  String detailReceivedKnown(String received, String expected) {
    return 'Received $received / $expected';
  }

  @override
  String detailReceivedUnknownSize(String received) {
    return 'Received $received (size unknown)';
  }

  @override
  String get playerProgressLabel => 'Playback progress';

  @override
  String get playerPauseTooltip => 'Pause playback (Space)';

  @override
  String get playerPlayTooltip => 'Play recording (Space)';

  @override
  String get playerBack5Tooltip => 'Back 5 s (←)';

  @override
  String get playerForward5Tooltip => 'Forward 5 s (→)';

  @override
  String get playerSpeedTooltip => 'Playback speed';

  @override
  String get batchRenameTokenOriginal => 'original';

  @override
  String get batchRenameTokenSequence => 'seq';

  @override
  String get batchRenameTokenSequencePadded => 'seq:02';

  @override
  String get batchRenameTokenDate => 'date';

  @override
  String get batchRenameTokenTime => 'time';

  @override
  String batchRenameDuplicateItem(int index) {
    return 'Duplicate of item $index';
  }

  @override
  String get batchRenameFileExists => 'A file with that name already exists';

  @override
  String get batchRenameFailedUnknown => 'Couldn’t rename. Try again later.';

  @override
  String batchRenameTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Rename $count recordings',
      one: 'Rename 1 recording',
    );
    return '$_temp0';
  }

  @override
  String batchRenameInsertTokenTooltip(String token) {
    return 'Insert $token at the cursor';
  }

  @override
  String get batchRenameTemplateLabel => 'Template';

  @override
  String batchRenameTemplateHint(String date, String seq) {
    return '$date Meeting $seq';
  }

  @override
  String get batchRenameApplyToAll => 'Apply to all';

  @override
  String get batchRenameResetTooltip => 'Reset template';

  @override
  String get batchRenameReset => 'Reset';

  @override
  String batchRenameRowSemantics(int index, String suffix) {
    return 'Item $index, suffix $suffix';
  }

  @override
  String batchRenameRowRenamed(String label, String name) {
    return '$label: Renamed to $name';
  }

  @override
  String batchRenameRowFailed(String label, String reason) {
    return '$label: Failed · $reason';
  }

  @override
  String batchRenameRowUnchanged(String label) {
    return '$label: Unchanged';
  }

  @override
  String batchRenameProgress(int done, int total) {
    return 'Renaming $done/$total…';
  }

  @override
  String get batchRenameRetryFailed => 'Retry failed';

  @override
  String batchRenameSubmit(int count) {
    return 'Rename $count';
  }

  @override
  String get batchRenameIntro =>
      'The name only changes the display label. The file name keeps the recording ID prefix to stay linked to the device recording.';

  @override
  String get batchRenamePreviewTitle => 'Per-item preview';

  @override
  String get selfTestTitle => 'Self-test';

  @override
  String get selfTestExplainer =>
      'Records 3 s to check the device’s raw input level; the result is saved as a local recording. The level excludes sound-field processing: the sound field only affects the virtual microphone output.';

  @override
  String selfTestLevelReadout(String rms, String peak) {
    return 'RMS $rms dBFS · peak $peak dBFS';
  }

  @override
  String selfTestResultReadout(String rms, String peak) {
    return 'Measured RMS $rms dBFS · peak $peak dBFS';
  }

  @override
  String get selfTestNoRecommendation =>
      'No clear sound-field recommendation. Keep listening with the current sound field.';

  @override
  String selfTestRecommendation(String profile, String description) {
    return 'Suggested: $profile sound field. $description';
  }

  @override
  String get selfTestRecommendationNote =>
      'Suggestions use this measured level; thresholds are a reference only and don’t replace your own listening.';

  @override
  String get selfTestApplyProfile => 'Use suggested sound field';

  @override
  String selfTestAppliedProfile(String profile) {
    return 'Switched to “$profile” sound field';
  }

  @override
  String get selfTestStart => 'Start self-test';

  @override
  String get selfTestStatusReady => 'Ready';

  @override
  String get selfTestStatusWaiting => 'Waiting for device audio…';

  @override
  String get selfTestStatusMeasuring => 'Measuring for 3 s…';

  @override
  String get selfTestStatusStopping => 'Ending self-test recording…';

  @override
  String get selfTestVerdictOk => 'Level OK';

  @override
  String get selfTestVerdictTooQuiet =>
      'Too quiet: move closer to the microphone or speak louder';

  @override
  String get selfTestVerdictClipping =>
      'Near clipping: move farther away or lower the volume';

  @override
  String get selfTestVerdictCancelled => 'Self-test cancelled';

  @override
  String get selfTestFailedRetry => 'Self-test failed. Try again.';

  @override
  String get selfTestFailedStartRefused =>
      'Couldn’t start: make sure the device is connected and not recording';

  @override
  String get selfTestFailedStartTimeout =>
      'Timed out waiting to start. Try again.';

  @override
  String get selfTestFailedNoSignal =>
      'No device audio received: make sure the device is recording';

  @override
  String get selfTestFailedInterrupted =>
      'The recording was interrupted. Try again.';

  @override
  String get selfTestFailedSuperseded => 'The self-test was cancelled';

  @override
  String get selfTestFailedStopTimeout =>
      'Timed out ending the recording. End the recording on the device.';

  @override
  String get selfTestFailedDisconnected =>
      'The device disconnected. Reconnect and try again.';

  @override
  String get transcribeConfirmTitle => 'Transcribe again?';

  @override
  String get transcribeConfirmBody =>
      'The new transcription will overwrite the existing transcript. The old translation won’t be shown again (its data stays on this Mac).';

  @override
  String get transcribeContinue => 'Continue transcribing';

  @override
  String get wavCleanupLoadFailed =>
      'Couldn’t count WAV files. Try again later.';

  @override
  String get wavCleanupDeleteDialogTitle => 'Delete these WAV files?';

  @override
  String wavCleanupDeleteDialogBody(int count, String size) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'the selected $count WAV files',
      one: 'the selected 1 WAV file',
    );
    return 'This permanently deletes $_temp0 (about $size) and keeps the matching Opus original, transcript, speaker names, and translation. Playback then creates Ogg on demand, and the app won’t automatically generate WAV for it again (unless the Opus is later replaced). Opus was only checked for size and frame alignment, not decodability; playback may fail if the Opus is damaged. This can’t be undone.\n\nThe device copy may already have been deleted automatically, so the local Opus may be the only copy.';
  }

  @override
  String get wavCleanupConfirm => 'Clean up';

  @override
  String get wavCleanupFailed => 'Cleanup failed. Try again later.';

  @override
  String get wavCleanupNothingToClean => 'No WAV files to clean up';

  @override
  String wavCleanupOutcomeSuccess(int count, String size) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Cleaned up $count WAV files, freed $size',
      one: 'Cleaned up 1 WAV file, freed $size',
    );
    return '$_temp0';
  }

  @override
  String wavCleanupOutcomePartial(int deleted, String size, int kept) {
    String _temp0 = intl.Intl.pluralLogic(
      deleted,
      locale: localeName,
      other: 'Cleaned up $deleted WAV files',
      one: 'Cleaned up 1 WAV file',
    );
    return '$_temp0, freed $size, kept $kept';
  }

  @override
  String wavCleanupRunHeadlinePartial(int deleted, String size, int kept) {
    String _temp0 = intl.Intl.pluralLogic(
      deleted,
      locale: localeName,
      other: 'Cleaned up $deleted WAV files',
      one: 'Cleaned up 1 WAV file',
    );
    return '$_temp0, freed $size; $kept kept.';
  }

  @override
  String get wavCleanupNothingCleaned => 'No WAV files were cleaned up.';

  @override
  String get wavCleanupPartialDialogTitle => 'Clean up unfinished files?';

  @override
  String wavCleanupPartialDialogBody(int count, String size) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files',
      one: '1 file',
    );
    return 'This permanently deletes .wav.part / .opus.part temp files idle for more than 10 minutes (about $_temp0, $size now).\n\nIt won’t delete .opus.incomplete, and won’t delete final .wav / .opus / .opus.bin files, transcripts, speaker names, or device recordings. The actual count comes from the execution result.';
  }

  @override
  String get wavCleanupPartialFailed =>
      'Couldn’t clean up unfinished files. Try again later.';

  @override
  String wavCleanupPartialSuccess(int count, String size) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Cleaned up $count files',
      one: 'Cleaned up 1 file',
    );
    return '$_temp0, freed $size';
  }

  @override
  String get wavCleanupPartialEmpty => 'No unfinished files to clean up';

  @override
  String get wavCleanupPartialNoneCleaned =>
      'No unfinished files were cleaned up';

  @override
  String get wavCleanupTitle => 'Clean up WAV copies';

  @override
  String get wavCleanupIntro =>
      'When a WAV and its original Opus both exist, you can delete the larger WAV. Opus, transcripts, and translations are kept; only recordings with a single Opus and an exactly matching WAV header/size are listed.';

  @override
  String get wavCleanupDeviceWarning =>
      'The device copy may already have been deleted automatically, so the local Opus may be the only copy.';

  @override
  String get wavCleanupLoadErrorHint =>
      'The local folder is temporarily unavailable. The last cleanup result (if any) is kept; rescan and try again.';

  @override
  String get wavCleanupRescan => 'Rescan';

  @override
  String wavCleanupLocalWavStats(int count, String size) {
    return 'Local WAV: $count · $size';
  }

  @override
  String wavCleanupOpusStats(int count, String size) {
    return 'Opus: $count · $size';
  }

  @override
  String wavCleanupIncompleteOpusStats(int count, String size) {
    return 'Unfinished .opus.incomplete: $count · $size';
  }

  @override
  String wavCleanupIncompleteOpusStatsWithTotal(
    int count,
    String size,
    String total,
  ) {
    return 'Unfinished .opus.incomplete: $count · $size · total $total';
  }

  @override
  String wavCleanupPartialWavStats(int count, String size) {
    return 'Unfinished .wav.part: $count · $size';
  }

  @override
  String wavCleanupTotalStats(String size) {
    return 'Total $size';
  }

  @override
  String wavCleanupRawOpusStats(int count, String size) {
    return 'Encrypted raw .opus.bin: $count · $size (not included in total)';
  }

  @override
  String wavCleanupReclaimableSummary(int count, String size) {
    return 'Reclaimable: $count · about $size';
  }

  @override
  String get wavCleanupScanNote =>
      'Scan result; every file is re-checked before cleanup, and mismatches are kept.';

  @override
  String get wavCleanupSelectPrompt =>
      'Select WAV files to clean up (none selected by default):';

  @override
  String wavCleanupSelectedTotal(int count, String size) {
    return 'Selected $count · about $size';
  }

  @override
  String get wavCleanupNoWav => 'There are no local WAV copies.';

  @override
  String get wavCleanupNothingCleanable =>
      'No WAV files to clean up. Only recordings with a single Opus, a matching WAV header/size, and no active recording or playback are listed; skip reasons are counted below.';

  @override
  String wavCleanupClaimSkips(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other:
          '$count WAV files await device-delete confirmation and are not cleaned up yet.',
      one: '1 WAV file awaits device-delete confirmation and is not cleaned up yet.',
    );
    return '$_temp0';
  }

  @override
  String wavCleanupOtherSkips(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other:
          '$count WAV files are skipped for now (missing a single Opus, or size/header/time mismatch).',
      one: '1 WAV file is skipped for now (missing a single Opus, or size/header/time mismatch).',
    );
    return '$_temp0';
  }

  @override
  String wavCleanupStalePartialsStats(int count, String size) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files',
      one: '1 file',
    );
    return 'Unfinished .wav.part / .opus.part: $_temp0 · $size (idle for more than 10 minutes)';
  }

  @override
  String get wavCleanupPartialsButton => 'Clean up unfinished files (.part)';

  @override
  String wavCleanupPartialFailedCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files couldn’t be deleted',
      one: '1 file couldn’t be deleted',
    );
    return '$_temp0';
  }

  @override
  String get wavCleanupRunning => 'Cleaning up. Don’t quit…';

  @override
  String get wavCleanupDateUnknown => 'Date unknown';

  @override
  String get deviceCommandBusy => 'Device command in progress. Please wait.';

  @override
  String get deviceDisconnectBlockedRecording =>
      'Can’t disconnect while recording';

  @override
  String get deviceTakeOpenHint =>
      'The device may still be recording. End the recording first.';

  @override
  String get deviceTakeUnknownHint =>
      'Take unconfirmed; tapping “Start recording” checks whether the device is still recording, or tap “End recording” to finish.';

  @override
  String get deviceBatteryReading => 'Reading battery…';

  @override
  String get deviceSectionPairing => 'Pairing and binding';

  @override
  String get deviceBound => 'Bound';

  @override
  String get deviceBind => 'Bind';

  @override
  String get deviceBoundTooltip => 'This device is already bound';

  @override
  String get deviceUnboundTooltip => 'This device is not bound';

  @override
  String get deviceSectionInfo => 'Device info';

  @override
  String get deviceInfoProduct => 'Product';

  @override
  String get deviceInfoSerial => 'Serial number';

  @override
  String get deviceInfoFirmware => 'Firmware version';

  @override
  String get deviceInfoStorage => 'Storage';

  @override
  String get deviceSectionDanger => 'Danger zone';

  @override
  String get deviceFactoryResetWarning =>
      'Factory reset clears device settings. Device recordings are not backed up automatically; download any you want to keep from the “On device” tab in the Library first.';

  @override
  String get deviceFactoryReset => 'Factory reset';

  @override
  String get deviceFactoryResetConfirmTitle => 'Reset to factory settings?';

  @override
  String get deviceFactoryResetConfirmBody1 =>
      'A reset command will be sent and the device will return to its default settings.';

  @override
  String get deviceFactoryResetConfirmBody2 =>
      'This won’t back up device recordings automatically. Download any recordings you want to keep from the “On device” tab in the Library first.';

  @override
  String get deviceFactoryResetConfirmAction => 'Confirm factory reset';

  @override
  String get deviceRecordingActive => 'Recording…';

  @override
  String get deviceSyncClock => 'Sync clock';

  @override
  String get deviceMicLabel => 'Mic';

  @override
  String get deviceBoxLabel => 'Case';

  @override
  String get deviceResetBlockedTransfer =>
      'Transferring recordings. Please wait.';

  @override
  String get deviceResetBlockedProcessing =>
      'Processing recordings. Please wait.';

  @override
  String get deviceResetBlockedStarting => 'Starting recording. Please wait.';

  @override
  String get deviceResetBlockedSaving => 'Saving the recording. Please wait.';

  @override
  String get deviceResetBlockedGeneric => 'Can’t reset the device right now';

  @override
  String get devicePairBlockedRecording =>
      'Can’t bind or unbind while recording. End the recording first.';

  @override
  String get devicePairBlockedTakeUnknown =>
      'Take unconfirmed. End the recording before binding or unbinding.';

  @override
  String get deviceConnectingDevice => 'Connecting to device…';

  @override
  String get deviceOfflineHint =>
      'Device disconnected. Scan below to reconnect.';

  @override
  String get deviceScanning => 'Scanning…';

  @override
  String get deviceReconnectBound => 'Reconnect bound device';

  @override
  String get deviceScanAndConnect => 'Scan and connect';

  @override
  String get deviceBoundOnDevice => 'Bound on device';

  @override
  String get deviceNoDeviceTitle => 'No device connected';

  @override
  String get deviceScanHint =>
      'Scan for nearby soundcore Work (D3200) and connect.';

  @override
  String get deviceOfflineSemantics => 'Device offline, Bluetooth disconnected';

  @override
  String get onboardTipRecordBody =>
      'Press the button to start recording\nPress again to end';

  @override
  String get onboardTipWearTitle => 'Wear the mic';

  @override
  String get onboardTipWearBody =>
      'Slide the magnetic clip open\nClip it to the edge of your clothing';

  @override
  String get onboardNext => 'Next';

  @override
  String get onboardTipSyncTitle => 'Download recordings';

  @override
  String get onboardTipSyncBody =>
      'Turn on “Auto transfer” in Settings to download recordings from the device';

  @override
  String get onboardGotIt => 'Got it';

  @override
  String get onboardCloseGuide => 'Close guide';

  @override
  String get onboardConnectSuccess => 'Connection successful';

  @override
  String get onboardConnectLost => 'Disconnected';

  @override
  String get onboardConnectLostBody =>
      'The device disconnected. Close this guide, then scan and reconnect.';

  @override
  String get onboardConnectFailedDetails => 'Connection failure details';

  @override
  String get scanGuideTitle => 'Place the mic in the charging case';

  @override
  String get scanGuideBody =>
      'Briefly press the button under the charging case to connect';

  @override
  String get scanWaitingBroadcast => 'Waiting for device broadcast…';

  @override
  String scanAdsSeen(int count) {
    return 'BLE devices seen: $count, no D3200 match — restart the recorder and try again';
  }

  @override
  String get scanFoundDevices => 'Devices found. Tap one to connect.';

  @override
  String get scanScanningMore => 'Still scanning…';

  @override
  String get scanConnectingPill => 'Connecting';

  @override
  String scanDeviceMacTail(String tail) {
    return 'MAC ...$tail';
  }

  @override
  String scanDeviceIdTail(String tail) {
    return 'ID ...$tail';
  }

  @override
  String get scanStatusBound => 'Bound here';

  @override
  String get scanStatusUnpaired => 'Unpaired';

  @override
  String get scanStatusBoundElsewhere => 'Bound elsewhere';

  @override
  String get scanBoundElsewhereTitle => 'Device bound to another device';

  @override
  String scanBoundElsewhereBody(String name, String tail) {
    return '“$name” ($tail) may belong to someone else and is already bound to another device. Continuing will try to bind it to this Mac.';
  }

  @override
  String get scanBoundElsewhereConfirm => 'Connect anyway';

  @override
  String get scanUnknownDeviceName => 'Unknown BLE device';

  @override
  String get settingsPageTitle => 'Preferences';

  @override
  String get settingsCategoryGeneral => 'General';

  @override
  String get settingsCategoryAudioDevice => 'Audio & Device';

  @override
  String get settingsCategorySpeech => 'Speech';

  @override
  String get settingsCategoryStorageDiagnostics => 'Storage & Diagnostics';

  @override
  String get settingsThemeTitle => 'Appearance';

  @override
  String get settingsThemeSubtitle =>
      'Follow System switches instantly with the macOS light or dark appearance.';

  @override
  String get settingsThemeSystem => 'Follow System';

  @override
  String get settingsThemeLight => 'Light';

  @override
  String get settingsThemeDark => 'Dark';

  @override
  String get settingsSectionGeneral => 'General';

  @override
  String get settingsSectionTransfer => 'Transfer';

  @override
  String get settingsAutoTransferTitle => 'Auto transfer';

  @override
  String get settingsAutoTransferSubtitleActive =>
      'Transferring unexported device recordings…';

  @override
  String get settingsAutoTransferSubtitleIdle =>
      'Automatically download recordings from the device';

  @override
  String get settingsSectionAudioProfile => 'Sound field';

  @override
  String get settingsAudioProfileNote =>
      'Affects only the virtual microphone output, not the original recordings on the device.';

  @override
  String get settingsSectionRetention => 'Recording storage and retention';

  @override
  String get settingsAutoDeleteTitle => 'Clean up device recordings after use';

  @override
  String get settingsAutoDeleteSubtitle =>
      'Deletes only device copies this app started and ended normally once the Mac copy is verified; all others stay.';

  @override
  String get settingsAutoWavTitle => 'Save an extra WAV copy';

  @override
  String get settingsAutoWavSubtitle =>
      'Also saves a 48 kHz WAV copy for new recordings (about 5.76 MB/min), using more storage.';

  @override
  String get settingsSectionAsr => 'Speech to text';

  @override
  String get settingsLocalStorageTitle => 'Local recordings folder';

  @override
  String get settingsLocalStorageSubtitle =>
      'Exported recordings stay on this Mac; the quarantine folder holds older files set aside when an ID is reused.';

  @override
  String get settingsOpenExportsAction => 'Open folder';

  @override
  String get settingsExportsMissing =>
      'The recordings folder does not exist yet';

  @override
  String get settingsExportsOpenFailed =>
      'Could not open the recordings folder';

  @override
  String get settingsSectionAudioPipeline => 'Audio pipeline';

  @override
  String get settingsAudioPipelineMicLabel => 'Virtual microphone';

  @override
  String get settingsAudioPipelineFormatLabel => 'Format';

  @override
  String get settingsAudioPipelineFormatValue => '48 kHz / PCM16 / Mono';

  @override
  String get settingsAudioPipelineTargetLabel => 'Target device';

  @override
  String get settingsSectionDiagnostics => 'Audio bridge and diagnostics';

  @override
  String get settingsSectionNotifications => 'Alerts';

  @override
  String get settingsSectionStartup => 'Startup & Window';

  @override
  String get settingsSaveWriteFailed => 'Save failed: couldn’t write settings';

  @override
  String get settingsWifiJoinModeTitle => 'How to join the device hotspot';

  @override
  String get settingsWifiJoinModeAuto => 'Automatic (recommended)';

  @override
  String get settingsWifiJoinModeManual => 'Manual';

  @override
  String get settingsWifiCapabilityNamed =>
      'The current network name is readable; the export switches back to it afterwards.';

  @override
  String get settingsWifiCapabilityUnnamed =>
      'The current network name is unavailable; after the export the hotspot is disconnected and the system reconnects automatically.';

  @override
  String get settingsWifiCapabilityNotAssociated =>
      'Not connected to Wi-Fi; the export disconnects the hotspot afterwards.';

  @override
  String get settingsWifiCapabilityOff =>
      'Wi-Fi is off. Turn it on before automatic joining.';

  @override
  String get settingsWifiCapabilityUnknown =>
      'Current Wi-Fi status is unavailable; the export does not join automatically and asks you to join manually.';

  @override
  String get connectionAutoRestoreGuardTitle => 'Stop headset mic takeover';

  @override
  String connectionAutoRestoreGuardSubtitle(String device) {
    return 'Off by default: this is the default-input guard (switch back to the default input automatically). It only tries to switch back when you were using $device as the default input and it was taken over because Bluetooth headphones were put on or taken off; manual input switches usually do not trigger a switch back, and actual behavior depends on how the system triggers the switch.';
  }

  @override
  String get connectionBluetoothConnectedRecording => 'Connected · Recording';

  @override
  String get connectionBluetoothBoundNotConnected => 'Bound, not connected';

  @override
  String get connectionStatusNotChecked => 'Not checked';

  @override
  String get connectionDriverNotInstalled => 'Not installed';

  @override
  String get connectionDriverInstalledUnavailable =>
      'Installed, device unavailable';

  @override
  String get connectionDriverInstalled => 'D3200Mic.driver installed';

  @override
  String connectionSystemInputOtherDevice(String device) {
    return 'Other device (not $device)';
  }

  @override
  String connectionSystemInputNamedDevice(String name, String device) {
    return '$name (not $device)';
  }

  @override
  String get connectionSystemInputUnreadable =>
      'Couldn’t read the system default input';

  @override
  String connectionDefaultInputSetToast(String device) {
    return 'Default input set: $device';
  }

  @override
  String connectionDefaultInputSwitchFailedToast(String device) {
    return 'Couldn’t switch automatically; tried to open System Settings. If it didn’t open, go to System Settings → Sound → Input and choose $device.';
  }

  @override
  String get connectionBluetoothDeviceLabel => 'Bluetooth device';

  @override
  String get connectionDriverLabel => 'Driver';

  @override
  String get connectionSystemInputLabel => 'System input';

  @override
  String get notifyMasterTitle => 'Enable alerts';

  @override
  String get notifyMasterSubtitle =>
      'Master switch: when off, in-app alerts and sounds are hidden; each alert type keeps its own setting.';

  @override
  String get notifyRecordingInterruptedTitle => 'Recording interrupted';

  @override
  String get notifyRecordingInterruptedSubtitle =>
      'Alert when the device disconnects or recording ends unexpectedly.';

  @override
  String get notifyLowBatteryTitle => 'Low device battery';

  @override
  String get notifyLowBatterySubtitle =>
      'Alert when the device battery is low and recording may stop.';

  @override
  String get notifyBridgeUnhealthyTitle => 'Bridge not ready';

  @override
  String get notifyBridgeUnhealthySubtitle =>
      'Alert when the virtual microphone temporarily cannot output audio.';

  @override
  String get notifyTranscriptionDoneTitle => 'Background transcription done';

  @override
  String get notifyTranscriptionDoneSubtitle =>
      'Alert when background transcription finishes after more than 30 s, to avoid interrupting your work.';

  @override
  String get notifyInputGuardPausedTitle => 'Auto-switch paused';

  @override
  String get notifyInputGuardPausedSubtitle =>
      'Alert when “Stop headset mic takeover” pauses after repeated triggers.';

  @override
  String get notifyAlertSoundTitle => 'Alert sound';

  @override
  String get notifyAlertSoundSubtitle =>
      'Play the system alert sound when an in-app alert appears.';

  @override
  String get startupOpenLoginItemsFailed =>
      'Couldn’t open Login Items settings. Open System Settings → General → Login Items manually.';

  @override
  String get startupLoginItemBusy => 'Updating login item status…';

  @override
  String get startupLoginItemLoading => 'Reading login item status…';

  @override
  String get startupLaunchAtLoginTitle => 'Launch at login';

  @override
  String get startupLaunchAtLoginSubtitle =>
      'Start in the menu bar automatically after logging in to macOS (uses the system login item).';

  @override
  String get startupLoginItemApprovalHint =>
      'Registered, but this app still needs permission. Open Login Items settings and turn on this app.';

  @override
  String get startupOpenLoginItems => 'Open Login Items settings';

  @override
  String get startupSilentStartTitle => 'Silent start';

  @override
  String get startupSilentStartSubtitle =>
      'After launch, show only the menu bar icon without opening the main window. You can still open the workbench from the menu bar.';

  @override
  String get startupHideOnCloseTitle => 'Hide to menu bar on close';

  @override
  String get startupHideOnCloseSubtitleOn =>
      'Clicking close hides the main window; the app and menu bar icon keep running.';

  @override
  String get startupHideOnCloseSubtitleOff =>
      'Clicking close quits the app. If recording, the recording ends safely first so the device file isn’t truncated.';

  @override
  String get bridgeLogOpenFailed => 'Couldn’t open the bridge log';

  @override
  String get bridgeLogEmpty => 'The bridge log is empty';

  @override
  String bridgeLogCopiedTail(int lines) {
    return 'Copied the last $lines lines';
  }

  @override
  String get bridgeLogReadFailed => 'Couldn’t read the bridge log';

  @override
  String get bridgeLogTitle => 'Bridge log';

  @override
  String get bridgeLogSubtitleExists =>
      'Helps diagnose soundcore Work silence, audio bridge restarts, and similar issues';

  @override
  String get bridgeLogSubtitleMissing =>
      'No log yet; it is created when the audio bridge starts';

  @override
  String get bridgeLogCopyTail => 'Copy last 50 lines';

  @override
  String get bridgeLogOpen => 'Open';

  @override
  String get bridgeMonitorIdleSleepTitle => 'Pause audio monitoring when idle';

  @override
  String get bridgeMonitorIdleSleepSubtitle =>
      'Pauses audio monitoring when idle so the mic indicator turns off; starts may lag. Applies next bridge start.';

  @override
  String settingsDiagnosticsExportSuccess(String name, int bytes) {
    return 'Diagnostics bundle exported: $name ($bytes bytes, redacted)';
  }

  @override
  String get settingsDiagnosticsExportFailed =>
      'Export failed: couldn’t write the diagnostics bundle. Check write permission for the destination folder, or choose another folder and try again.';

  @override
  String get settingsQuarantineMissing =>
      'Quarantine folder not created yet: it is created only when a new recording reuses an existing recording ID and the old file must be quarantined.';

  @override
  String get settingsQuarantineOpenFailed =>
      'Couldn’t open the quarantine folder. Try again later, or view the .quarantine folder under the exports directory in Finder.';

  @override
  String get settingsDiagnosticsExportAction => 'Export…';

  @override
  String get settingsDiagnosticsBundleTitle => 'Diagnostics bundle';

  @override
  String get settingsDiagnosticsBundleSubtitle =>
      'Exports redacted diagnostics for troubleshooting audio, connection, or transcription issues.';

  @override
  String get settingsOpenQuarantineAction => 'Quarantine folder';

  @override
  String get settingsDeviceRecheckAction => 'Recheck and delete device copy';

  @override
  String get settingsDeviceCleanupTitle => 'Clean up device copies';

  @override
  String get settingsDeviceCleanupSubtitle =>
      'Lists recordings still on the device so you can recheck and delete them; Mac copies are kept.';

  @override
  String get settingsDeviceCleanupAction => 'Clean up…';

  @override
  String get settingsDeviceRecheckReasonLocalIncomplete =>
      'The local copy is not confirmed complete';

  @override
  String get settingsDeviceRecheckReasonManifestPending =>
      'The device copy is not listed in the device manifest yet';

  @override
  String get settingsDeviceRecheckReasonManifestStale =>
      'The device copy changed after the recording ended';

  @override
  String get settingsDeviceRecheckReasonDeviceBusy =>
      'The device is busy or recording';

  @override
  String get settingsDeviceRecheckReasonAwaitingConfirmation =>
      'The device has not confirmed the delete result';

  @override
  String get settingsDeviceRecheckReasonPausedTake =>
      'This recording includes a pause';

  @override
  String get settingsDeviceRecheckReasonInterruptedTake =>
      'The connection dropped during recording';

  @override
  String get settingsDeviceRecheckReasonDeviceKeyTake =>
      'This recording was not ended by this app';

  @override
  String get settingsDeviceRecheckReasonManifestMismatch =>
      'The device copy doesn’t match the local copy';

  @override
  String get settingsDeviceRecheckReasonAckRejected =>
      'The device rejected the delete request';

  @override
  String get settingsDeviceRecheckReasonStillPresent =>
      'The device copy is still on the device';

  @override
  String get settingsDeviceRecheckReasonSupersededByNewTake =>
      'A new recording started, so the previous copy won’t be deleted';

  @override
  String get settingsDeviceRecheckReasonFileIdReused =>
      'The device copy ID changed';

  @override
  String get settingsDeviceRecheckReasonAutoDeleteDisabled =>
      '“Clean up device recordings after use” is off';

  @override
  String get settingsDeviceRecheckReasonListTimeout =>
      'Timed out reading the device manifest';

  @override
  String get settingsDeviceRecheckReasonDisconnected =>
      'The device is disconnected';

  @override
  String get settingsDeviceRecheckReasonConfirmed =>
      'Deletion did not complete';

  @override
  String get settingsDeviceRecheckReasonUnknown =>
      'Current conditions are not met';

  @override
  String get settingsDeviceRecheckStatusPendingLocalConfirmed =>
      'Local live copy complete · device copy pending deletion';

  @override
  String get settingsDeviceRecheckStatusPending =>
      'Device copy pending deletion';

  @override
  String get settingsDeviceRecheckStatusDeletedLocalConfirmed =>
      'Local copy confirmed · device copy deleted';

  @override
  String get settingsDeviceRecheckStatusDeleted => 'Device copy deleted';

  @override
  String get settingsDeviceRecheckStatusUnknown =>
      'Delete status unknown · device copy may still exist';

  @override
  String get settingsDeviceRecheckStatusKeptLocalIncomplete =>
      'Local copy unconfirmed · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptManifestMismatch =>
      'Local copy confirmed · device copy differs from local copy, kept';

  @override
  String get settingsDeviceRecheckStatusKeptManifestStale =>
      'Device copy changed after recording ended · kept';

  @override
  String get settingsDeviceRecheckStatusKeptPausedTake =>
      'Recording includes a pause · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptInterruptedTake =>
      'Connection dropped during recording · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptDeviceKeyTake =>
      'Recording not ended by this app · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptAutoDeleteDisabled =>
      'Auto-cleanup off · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptAckRejected =>
      'Device rejected delete request · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptStillPresent =>
      'Device copy still on device · can retry deletion';

  @override
  String get settingsDeviceRecheckStatusKeptSuperseded =>
      'New recording started · previous device copy kept';

  @override
  String get settingsDeviceRecheckStatusKeptFileIdReused =>
      'Device copy ID changed · kept';

  @override
  String get settingsDeviceRecheckStatusKeptLocalConfirmed =>
      'Local copy confirmed · device copy kept';

  @override
  String get settingsDeviceRecheckStatusKept => 'Device copy kept';

  @override
  String settingsDeviceRecheckKept(String reason) {
    return 'Kept: $reason';
  }

  @override
  String settingsDeviceRecheckUnavailableWithReason(
    String reason,
    String hint,
  ) {
    return 'Unavailable: $reason. $hint';
  }

  @override
  String settingsDeviceRecheckUnavailable(String hint) {
    return 'Unavailable: could not confirm. $hint';
  }

  @override
  String get settingsDeviceRecheckUnavailableHint =>
      'Connect the device, turn on “Clean up device recordings after use”, and wait for recording, export, or cleanup to finish, then try again';

  @override
  String get settingsDeviceRecheckResultDeleted => 'Deleted device copy';

  @override
  String get settingsDeviceRecheckConfirmTitle => 'Delete device copy?';

  @override
  String get settingsDeviceRecheckConfirmBody =>
      'The device copy is deleted only if the same integrity and device manifest checks pass; the Mac local copy is kept. This action cannot be undone.';

  @override
  String get settingsDeviceRecheckConfirmDelete => 'Confirm delete';

  @override
  String get settingsDeviceRecheckEmpty =>
      'There are no device copies to recheck.';

  @override
  String get settingsDeviceRecheckRun => 'Recheck';

  @override
  String get bridgeStatusLabel => 'Bridge status';

  @override
  String asrSettingsTimeoutRangeError(int minMs, int maxMs, int defaultMs) {
    return 'Request timeout must be $minMs-$maxMs ms (1-120 s, default $defaultMs)';
  }

  @override
  String asrSettingsChunkRangeError(
    int minSeconds,
    int maxSeconds,
    int defaultSeconds,
  ) {
    return 'Batch chunk must be an integer from $minSeconds-$maxSeconds s (default $defaultSeconds)';
  }

  @override
  String asrSettingsUnsavedSnack(String error) {
    return 'Not saved: $error';
  }

  @override
  String asrSettingsNotTestedSnack(String error) {
    return 'Not tested: $error';
  }

  @override
  String get asrSettingsSwitchTitle => 'Auto-transcribe recordings';

  @override
  String get asrSettingsLoadingConfig => 'Loading service configuration…';

  @override
  String get asrSettingsBaseUrlLabel => 'Service URL';

  @override
  String get asrSettingsHideKeyTooltip => 'Hide API Key';

  @override
  String get asrSettingsShowKeyTooltip => 'Show API Key';

  @override
  String get asrSettingsClearSavedKey => 'Clear saved API Key';

  @override
  String get asrSettingsClearKeyPending => 'API Key will be cleared on save';

  @override
  String get asrSettingsModelLabel => 'Model';

  @override
  String get asrSettingsModelHint => 'Leave blank to use the server default';

  @override
  String get asrSettingsLanguageLabel => 'Language';

  @override
  String get asrSettingsLanguageHint => 'zh / en; blank for auto';

  @override
  String get asrSettingsProtocolHint =>
      'Native /inference always uses batch mode; API Key can be left blank (sent anonymously).';

  @override
  String get asrSettingsChunkLabel => 'Batch chunk (s)';

  @override
  String asrSettingsDefaultHint(int value) {
    return 'Default: $value';
  }

  @override
  String get asrSettingsTimeoutLabel => 'Request timeout (ms)';

  @override
  String get asrSettingsTesting => 'Testing…';

  @override
  String get asrSettingsTestAction => 'Send test audio';

  @override
  String get asrSettingsSaveAction => 'Save';

  @override
  String get asrSettingsSubtitleUnconfigured =>
      'ASR service not configured; enter an address to enable it.';

  @override
  String get asrSettingsSubtitleUnavailable =>
      'ASR service unavailable; the feature is disabled and recording is unaffected.';

  @override
  String get asrSettingsSubtitleStarting =>
      'Connecting to the ASR service… live drafts appear while recording.';

  @override
  String get asrSettingsSubtitleReady =>
      'ASR service ready. Live drafts appear while recording, and the full text is refined after it ends.';

  @override
  String get asrSettingsSubtitleFailed =>
      'ASR service session interrupted; recording is unaffected.';

  @override
  String get asrSettingsSubtitleStopped =>
      'When on, live text drafts appear while recording and the full text is refined after it ends. Off by default.';

  @override
  String get asrSettingsTestResultHint =>
      'This only proves the service accepted the upload and returned a response; streaming mode still needs verification with a real recording.';

  @override
  String get presetLabelLocal => 'Local service';

  @override
  String get asrConfigModeAuto => 'Auto';

  @override
  String get asrConfigModeStream => 'Stream';

  @override
  String get asrConfigModeBatch => 'Batch';

  @override
  String get asrConfigProtocolOpenAi => 'OpenAI-compatible';

  @override
  String get asrConfigProtocolInference => 'Native /inference';

  @override
  String statusAutoRetry(String reason, int seconds) {
    return '$reason. Retrying in ${seconds}s…';
  }

  @override
  String get statusReasonDeviceNotFound => 'Bound device not found';

  @override
  String get statusReasonScanStartFailed => 'Scan failed to start';

  @override
  String get statusAutoStartCancelled => 'Auto-start cancelled';

  @override
  String get statusShortcutNotStarted => 'Shortcut recording didn’t start';

  @override
  String get statusShortcutStarting => 'Starting shortcut recording…';

  @override
  String get statusShortcutPreparingConnection =>
      'Shortcut recording: preparing connection…';

  @override
  String statusShortcutConnecting(String name) {
    return 'Shortcut recording: connecting to $name…';
  }

  @override
  String get statusNoActiveRecording => 'No recording in progress';

  @override
  String get statusNoPausedRecording => 'No paused recording';

  @override
  String get statusCheckingBluetooth => 'Checking Bluetooth…';

  @override
  String statusRestoringConnection(String name) {
    return 'Restoring connection to $name…';
  }

  @override
  String get statusScanningSoundcore => 'Scanning for soundcore Work (D3200)…';

  @override
  String statusConnectingTo(String name) {
    return 'Connecting to $name…';
  }

  @override
  String statusBatchDownloaded(int count) {
    return 'Downloaded recordings: $count';
  }

  @override
  String statusBatchDownloadedPartial(int downloaded, int pending) {
    return 'Downloaded recordings: $downloaded; unfinished: $pending';
  }

  @override
  String get statusBatchDownloadStopped => 'Batch download stopped';

  @override
  String get statusSelectedHaveLocalCopy =>
      'All selected recordings already have local copies';

  @override
  String statusSavedCopies(int audios, int transcripts) {
    String _temp0 = intl.Intl.pluralLogic(
      audios,
      locale: localeName,
      other: '$audios recordings',
      one: '1 recording',
    );
    String _temp1 = intl.Intl.pluralLogic(
      transcripts,
      locale: localeName,
      other: '$transcripts transcripts',
      one: '1 transcript',
    );
    return 'Saved copies: $_temp0, $_temp1';
  }

  @override
  String statusSavedCopiesWithFailures(int audios, int failed) {
    String _temp0 = intl.Intl.pluralLogic(
      audios,
      locale: localeName,
      other: '$audios recordings',
      one: '1 recording',
    );
    return 'Save complete: $_temp0, $failed failed';
  }

  @override
  String statusDeletedLocal(int count) {
    return 'Deleted local recordings: $count';
  }

  @override
  String statusRenamedTo(String name) {
    return 'Renamed to $name';
  }

  @override
  String statusRenameSummaryRenamedUnchanged(int renamed, int unchanged) {
    return 'Renamed recordings: $renamed; unchanged: $unchanged';
  }

  @override
  String statusRenameSummaryAll(int renamed, int unchanged, int failed) {
    return 'Renamed recordings: $renamed; unchanged: $unchanged; failed: $failed';
  }

  @override
  String statusRenameSummaryUnchanged(int count) {
    return 'Unchanged: $count';
  }

  @override
  String statusRenameSummaryUnchangedFailed(int unchanged, int failed) {
    return 'Unchanged: $unchanged; failed: $failed';
  }

  @override
  String statusRenameSummaryFailed(int count) {
    return 'Failed: $count';
  }

  @override
  String get statusDeleteUnavailable => 'Can’t delete right now';

  @override
  String get statusDeletingFiles => 'Deleting files…';

  @override
  String statusDeletingProgress(int index, int total) {
    return 'Deleting $index/$total…';
  }

  @override
  String get statusDeleteResultUnconfirmed => 'Delete result unconfirmed';

  @override
  String get statusPreparingDownload => 'Preparing download…';

  @override
  String get statusOpeningDeviceWifi => 'Turning on device Wi-Fi…';

  @override
  String statusConnectDeviceWifi(String ssid) {
    return 'Join Wi-Fi “$ssid”, then continue the export.';
  }

  @override
  String get statusWifiTransferDecrypting =>
      'Transferring over Wi-Fi and decrypting…';

  @override
  String get statusWifiTransferring => 'Transferring over Wi-Fi…';

  @override
  String get statusExportFailed => 'Export failed';

  @override
  String get statusCannotPlay => 'Can’t play';

  @override
  String statusPreparingPlaybackNamed(String name) {
    return 'Preparing playback of $name…';
  }

  @override
  String statusPlayingNamed(String name) {
    return 'Playing $name';
  }

  @override
  String get statusCredentialsCopied => 'Credentials copied';

  @override
  String statusWifiCredentialsClipboard(String ssid, String password) {
    return 'SSID: $ssid\nPassword: $password';
  }

  @override
  String get statusCurrentRecordingTitle => 'Current recording';

  @override
  String get statusRecordingStopped => 'Recording stopped';

  @override
  String statusStateWithDuration(String label, int durationSec) {
    return '$label (${durationSec}s)';
  }

  @override
  String get statusRecordingSaving => 'Saving recording';

  @override
  String get statusExportingRecording => 'Exporting recording';

  @override
  String get statusDeviceAlreadyRecording => 'Device is already recording';

  @override
  String get statusDeviceRecordingUnknown =>
      'Can’t confirm the device recording state';

  @override
  String get statusDeviceIdleUnconfirmed =>
      'Can’t confirm the device is idle. Try again.';

  @override
  String get statusSavingPreviousTake =>
      'Saving the previous recording; auto-start queued…';

  @override
  String statusLiveRecordingSaved(String name, String size) {
    return 'Live recording saved: $name ($size KB)';
  }

  @override
  String get statusDecryptFailedReconnect =>
      'The recording can’t be decrypted right now. Reconnect the device and try again.';

  @override
  String get statusLiveWaitingForFile =>
      'Live transfer: waiting for the current recording file…';

  @override
  String get statusCheckingUnexported => 'Checking for unexported recordings…';

  @override
  String get statusWaitingForRecordingStart =>
      'Waiting for recording to start…';

  @override
  String get statusReceivingRecording => 'Receiving recording…';

  @override
  String get statusAutoConnectingBound =>
      'Auto-connecting to the bound device…';

  @override
  String get statusDeviceResetDone => 'Factory reset done';

  @override
  String get errorDeviceResetFailed => 'Reset failed';

  @override
  String get statusClockSynced => 'Clock synced';

  @override
  String get errorClockSyncFailed => 'Clock sync failed';

  @override
  String get statusDeviceReady => 'Device ready';

  @override
  String get statusDevicePrepareFailed => 'Device setup failed. Reconnect.';

  @override
  String get statusTranscriptionUnpersisted =>
      'Transcribed, but couldn’t write to the local transcript store. It may be lost after restart.';

  @override
  String get statusSkipped => 'Skipped';

  @override
  String statusWavCleanupPartialKept(int deleted, int kept) {
    String _temp0 = intl.Intl.pluralLogic(
      deleted,
      locale: localeName,
      other: 'Cleaned up $deleted WAV files',
      one: 'Cleaned up 1 WAV file',
    );
    return '$_temp0, kept $kept';
  }

  @override
  String get errorAllExported => 'All recordings are already exported';

  @override
  String get errorSelectedExported =>
      'Selected recordings are already exported';

  @override
  String get errorAppExiting => 'The app is exiting';

  @override
  String get errorAutoTransferBusy =>
      'Auto transfer is in progress. Try again later.';

  @override
  String get errorBatchDownloadBusy =>
      'Batch download is in progress. Try again later.';

  @override
  String get errorConnectionInterrupted => 'Connection interrupted';

  @override
  String get errorDownloadCancelled => 'Download cancelled';

  @override
  String get statusDownloadFailed => 'Download failed';

  @override
  String get errorRecordingInUse => 'Recording in use';

  @override
  String get errorBatchDownloadStoppedDisconnected =>
      'Connection lost. Batch download stopped.';

  @override
  String get errorBatchDownloadStoppedRecordingInUse =>
      'Recording in use. Batch download stopped.';

  @override
  String errorBatchDownloadIncomplete(int count) {
    return 'Recordings not finished: $count';
  }

  @override
  String get errorBatchDownloadInProgressExport =>
      'Batch download in progress. Export later.';

  @override
  String get errorConnectBleFirst => 'Connect over BLE first';

  @override
  String get errorConnectionSwitched => 'Connection switched';

  @override
  String get errorConnectionNotKept => 'Connection was not maintained';

  @override
  String get errorDeleteAfterSave => 'Delete after the recording is saved';

  @override
  String get errorDeleteFailedRetry => 'Couldn’t delete. Try again later.';

  @override
  String errorDeleteUnconfirmedRefresh(int count) {
    return 'Unconfirmed deletions: $count. Refresh and try again.';
  }

  @override
  String get errorDestinationNotWritable =>
      'Couldn’t write to the selected folder. Choose another location and try again.';

  @override
  String get errorDeviceAlreadyRecording =>
      'The device is already recording. End the current recording on the device first.';

  @override
  String get errorDeviceBusyLater => 'The device is busy. Try again later.';

  @override
  String get errorDeviceBusyPressAgain =>
      'The device is busy. Press the button again later.';

  @override
  String get errorDeviceDeleteConfirming =>
      'Device delete is awaiting confirmation. Try again later.';

  @override
  String get errorDeviceMayBeRecording =>
      'The device may already be recording. Try again later.';

  @override
  String get errorDeviceMayStillRecord =>
      'The device may still be recording. Reconnect or end the recording on the device first.';

  @override
  String get errorDeviceNotReadyLive =>
      'The device isn’t ready to receive live audio.';

  @override
  String get statusDevicePrepareTimeout => 'Device setup timed out. Reconnect.';

  @override
  String get errorDeviceNotInScan =>
      'The device is no longer in the scan results. Scan again.';

  @override
  String get errorNoSavedDevice =>
      'No saved device. Scan for nearby devices first.';

  @override
  String get errorDeviceStillRecordingDisconnect =>
      'The device may still be recording. End the recording before disconnecting.';

  @override
  String get errorEncryptedFileCannotExport =>
      'Encrypted file can’t be exported';

  @override
  String get errorExportingCannotConnect =>
      'Exporting a recording. Connect later.';

  @override
  String get errorExportingCannotStart =>
      'Exporting a recording. Start a new recording later.';

  @override
  String get errorFileEmptyCannotPlay =>
      'The file is empty and can’t be played';

  @override
  String get errorFileNotFound => 'File doesn’t exist';

  @override
  String errorFileFailureLine(String name, String reason) {
    return '$name: $reason';
  }

  @override
  String get errorRecordingFileMissing => 'Recording file doesn’t exist';

  @override
  String get errorFileGoneRefresh =>
      'The file no longer exists. Refresh the list.';

  @override
  String errorInvalidPlayableAudio(int bytes) {
    return 'Invalid packaged audio ($bytes B)';
  }

  @override
  String get errorLocalDirInaccessible =>
      'The local recordings folder is temporarily unavailable. Nothing was deleted; check permissions and try again.';

  @override
  String get errorNoFilesSelected => 'No files selected';

  @override
  String get errorNotConnectedDeleteAfterSave =>
      'Not connected; delete after the recording is saved';

  @override
  String get errorPausedResumeOrStop =>
      'Recording is paused. Resume or end the recording first.';

  @override
  String get errorPlaybackControlFailed =>
      'Couldn’t control playback. Reopen the recording.';

  @override
  String get errorPlaybackFailedRedownload =>
      'Couldn’t play the recording. Download it again and retry.';

  @override
  String get errorPlaybackSpeedFailed =>
      'Couldn’t change playback speed. Try again.';

  @override
  String get errorPlayableFileFailed => 'Couldn’t create a playable file';

  @override
  String get errorPreviousRecordingSaving =>
      'The previous recording is still saving. Start again later.';

  @override
  String get errorRecordingNotFoundRedownload =>
      'Recording not found. Download it again.';

  @override
  String get errorRecordingNotFoundRefresh =>
      'The recording doesn’t exist. Refresh and try again.';

  @override
  String get errorShortcutScanTimeout =>
      'No bound recorder found within 30 s. Move closer to the device and try again.';

  @override
  String get errorShortcutTargetChanged =>
      'The shortcut recording target changed. Reconnect and try again.';

  @override
  String get errorShortcutConnectionEnding =>
      'The connection is ending. Try again later.';

  @override
  String get errorShortcutNoBoundDevice =>
      'No bound recorder found. Connect the device in the app first.';

  @override
  String get errorSpeakerNameTooLong =>
      'Speaker name can’t exceed 40 characters.';

  @override
  String get errorSpeakerNotFound => 'Speaker not found';

  @override
  String get errorSaveBeforeReset => 'Reset after the recording is saved';

  @override
  String get errorSaveBeforeExport => 'Export after the recording is saved';

  @override
  String get errorSavingTryAgainButton =>
      'The recording is still saving. Press the button again later.';

  @override
  String get errorTranscriptionBusy => 'A transcription is already running.';

  @override
  String get errorTranscriptionEmpty => 'No text recognized.';

  @override
  String errorTranscriptionFailed(String detail) {
    return 'Transcription failed: $detail';
  }

  @override
  String get errorTranscriptionInProgress =>
      'Transcribing a recording. Try again later.';

  @override
  String get errorTranscriptStoreUnreadable =>
      'Couldn’t read local transcripts. Restart the app and try again.';

  @override
  String get errorUnknownRecordingId => 'Couldn’t identify the recording ID.';

  @override
  String get errorWavCleanupStale =>
      'The selected WAV files changed. Refresh and try again.';

  @override
  String get errorWavCleanupTranscriptSaveFailed =>
      'Couldn’t save transcripts. WAV files were kept.';

  @override
  String get errorWavCleanupTranscriptUnreadable =>
      'Couldn’t read local transcripts. WAV files were kept.';

  @override
  String get errorWavCleanupNothingSelected =>
      'No WAV files selected for cleanup';

  @override
  String get errorTransferBusyRetry =>
      'An export or download is in progress. Try again later.';

  @override
  String get errorCannotStartRecording => 'Couldn’t start recording';

  @override
  String get errorSaveThenRetry => 'Try again after the recording is saved';

  @override
  String get errorWriteTranscriptFailed => 'Couldn’t write the transcript';

  @override
  String get errorCleanupStateWriteFailed =>
      'Couldn’t record the cleanup state';

  @override
  String get errorDisconnectedReconnect =>
      'Connection lost. Reconnect and try again.';

  @override
  String get errorDeviceWifiNotReady =>
      'Device Wi-Fi isn’t ready. Restart the export.';

  @override
  String get errorSeekFailed => 'Couldn’t seek. Try again.';

  @override
  String get errorDisconnectBlockedRecording =>
      'Can’t disconnect while recording. End the recording first.';

  @override
  String get errorConnectBlockedRecording =>
      'Can’t connect while recording. End the recording first.';

  @override
  String get errorPreviousSaveTimeout =>
      'Saving the previous recording timed out. Start again later.';

  @override
  String get snapshotBusyDownloading => 'Downloading…';

  @override
  String get snapshotBusyDeleting => 'Deleting…';

  @override
  String get snapshotBusySyncing => 'Syncing…';

  @override
  String get snapshotBusySaving => 'Saving…';

  @override
  String get snapshotBusyWorking => 'Processing…';

  @override
  String get snapshotStateSavingPrevious => 'Saving previous…';

  @override
  String get snapshotStatusReceivingAudio => 'Receiving audio';

  @override
  String snapshotStatusRecordedElapsed(String elapsed) {
    return 'Recorded $elapsed';
  }

  @override
  String get snapshotStatusPausedKept => 'Paused: recording kept on device';

  @override
  String get snapshotStatusDeviceButtonTake =>
      'Device button · End on recorder';

  @override
  String get snapshotStatusDeviceButtonTakePaused =>
      'Device button · Use the recorder';

  @override
  String get snapshotStatusTakeUnconfirmed => 'Unconfirmed · End on recorder';

  @override
  String get detailDeviceTakeTitle => 'Device-started';

  @override
  String get detailDeviceTakeHint =>
      'End it on the recorder. The device recording is kept.';

  @override
  String get deviceTakeReadOnly =>
      'This recording was started with the device button. Control it on the recorder.';

  @override
  String get takeUnconfirmedReadOnly =>
      'Take unconfirmed. Control the recording on the recorder.';

  @override
  String get snapshotBridgeError => 'Bridge error';

  @override
  String snapshotBridgeErrorReason(String reason) {
    return 'Bridge error: $reason';
  }

  @override
  String snapshotBridgeErrorWithStep(String reason, String nextStep) {
    return 'Bridge error: $reason. $nextStep';
  }

  @override
  String snapshotBridgeNotReadyReason(String reason) {
    return 'Bridge not ready: $reason';
  }

  @override
  String snapshotBridgeNotReadyWithStep(String reason, String nextStep) {
    return 'Bridge not ready: $reason. $nextStep';
  }

  @override
  String storageLocalSummary(int count, String size) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count recordings',
      one: '1 recording',
    );
    return '$_temp0 · $size';
  }

  @override
  String storagePendingDeleteLabel(int count) {
    return 'Pending auto-delete: $count';
  }

  @override
  String storageWavSummary(int count, String size) {
    return 'WAV $count · about $size reclaimable';
  }

  @override
  String get errorListFilesFailed => 'Couldn’t load the recordings. Try again.';

  @override
  String statusRecordingCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count recordings',
      one: '1 recording',
    );
    return '$_temp0';
  }

  @override
  String get errorRefreshTimeout => 'Refresh timed out. Pull to try again.';

  @override
  String get errorLoadAllRecordingsFailed =>
      'Couldn’t load all recordings. Refresh to try again.';

  @override
  String statusListingFilesCount(int count) {
    return 'Loading recordings… ($count)';
  }

  @override
  String statusRecordingsPageTimeout(int count, int page) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count recordings',
      one: '1 recording',
    );
    return '$_temp0 (page $page did not respond)';
  }

  @override
  String get statusExportsUpToDate => 'Exported recordings are up to date';

  @override
  String statusAutoTransfer(int completed, int total, String title) {
    return 'Auto transfer $completed/$total · $title';
  }

  @override
  String statusAutoTransferProgress(
    int completed,
    int total,
    int percent,
    String received,
    String expected,
    String title,
  ) {
    return 'Auto transfer $completed/$total $percent% · $received / $expected · $title';
  }

  @override
  String statusAutoTransferUnknownSize(
    int completed,
    int total,
    String received,
    String title,
  ) {
    return 'Auto transfer $completed/$total · received $received (size unknown) · $title';
  }

  @override
  String errorAutoTransferFailed(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count recordings failed',
      one: '1 recording failed',
    );
    return '$_temp0 to auto-transfer. Refresh to retry.';
  }

  @override
  String statusAutoTransferDone(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Auto-transferred $count recordings',
      one: 'Auto-transferred 1 recording',
    );
    return '$_temp0';
  }

  @override
  String get statusAutoTransferIncomplete => 'Auto transfer incomplete';

  @override
  String statusMicBoxBattery(String mic, String box) {
    return 'Mic $mic% · Case $box%';
  }

  @override
  String get statusCharging => 'Charging…';

  @override
  String get statusNotCharging => 'Not charging';

  @override
  String get statusFileListRejected =>
      'The device rejected the recording list request';

  @override
  String get errorFileListRejectedFirmware =>
      'The device rejected the recording list request. This firmware may require the official app’s authorization.';

  @override
  String get statusFileDeleted => 'File deleted';

  @override
  String get statusDeleteFailed => 'Delete failed';

  @override
  String get statusUnbound => 'Unbound (you can scan and connect again)';

  @override
  String get statusUnbindUnconfirmed => 'Unbind result unconfirmed';

  @override
  String get errorUnbindUnconfirmed =>
      'Unbind result unconfirmed. Reconnect and check the device state.';

  @override
  String get statusUnbindFailed => 'Unbind failed';

  @override
  String get errorUnbindFailed => 'Unbind failed. Reconnect and try again.';

  @override
  String get statusBindUnconfirmed => 'Bind result unconfirmed';

  @override
  String get errorBindUnconfirmed =>
      'Bind result unconfirmed. Reconnect and check the binding status.';

  @override
  String get statusBindFailed => 'Bind failed';

  @override
  String get errorBindFailed => 'Bind failed. Reconnect and try again.';

  @override
  String get statusBindConfirmUnconfirmed => 'Bind confirmation unconfirmed';

  @override
  String get errorBindConfirmUnconfirmed =>
      'Bind confirmation unconfirmed. Reconnect and check the binding status.';

  @override
  String get statusBindConfirmFailed => 'Bind confirmation failed';

  @override
  String statusDownloadingFile(String title) {
    return 'Downloading $title…';
  }

  @override
  String statusDownloadedFile(String title) {
    return 'Downloaded $title';
  }

  @override
  String get statusDownloadCancelled => 'Download cancelled';

  @override
  String get errorDownloadFailed =>
      'Download failed. Reconnect the device and try again.';

  @override
  String statusDownloadingProgress(
    int percent,
    String received,
    String expected,
    String title,
  ) {
    return 'Downloading $percent% · $received / $expected · $title';
  }

  @override
  String statusDownloadingUnknownSize(String received, String title) {
    return 'Downloading · received $received (size unknown) · $title';
  }

  @override
  String statusConnectWifiHotspot(String ssid) {
    return 'Connect to Wi-Fi “$ssid” and wait for the network…';
  }

  @override
  String get statusAutoJoinHotspotFailed =>
      'Couldn’t auto-join the device hotspot. Join it manually, then continue the export.';

  @override
  String get errorExportWavConversionPartial =>
      'WAV conversion failed and some files didn’t pass the integrity check. Export again.';

  @override
  String get errorExportWavConversionFailed =>
      'WAV conversion failed. Export again.';

  @override
  String get errorExportIntegrityFailed =>
      'The integrity check failed. Export again.';

  @override
  String get errorExportNoUsableFiles =>
      'No usable files to export. Try again.';

  @override
  String get statusExportDoneNoFiles =>
      'Export finished with no complete files';

  @override
  String statusExportedFiles(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Exported $count complete files',
      one: 'Exported 1 complete file',
    );
    return '$_temp0';
  }

  @override
  String statusExportedFilesDecrypted(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Exported $count complete files (decrypted)',
      one: 'Exported 1 complete file (decrypted)',
    );
    return '$_temp0';
  }

  @override
  String get statusDeviceRecordingDeleted =>
      'Device recording deleted (this recording)';

  @override
  String get statusDeleteUnconfirmed => 'Delete unconfirmed';

  @override
  String get errorDeleteUnconfirmedReconnect =>
      'Delete result unconfirmed. Reconnect and refresh.';

  @override
  String get errorDeleteUnconfirmedRetry =>
      'Delete result unconfirmed. Try again.';

  @override
  String get wavCleanupStateCleanupRunning =>
      'Cleaning up WAV files. Try again shortly.';

  @override
  String get wavCleanupStateRecordingInUse =>
      'Recording in use. Clean up after it ends.';

  @override
  String get wavCleanupStateRecordingPaused =>
      'Recording paused. Clean up after it ends.';

  @override
  String get wavCleanupStateReceivingRecording =>
      'Receiving audio. Clean up after it ends.';

  @override
  String get wavCleanupStateStartingRecording =>
      'Starting recording. Try again shortly.';

  @override
  String get wavCleanupStateDeviceRecording =>
      'The device is recording. Clean up after it ends.';

  @override
  String get wavCleanupStatePreparingPlayback =>
      'Preparing playback files. Try again shortly.';

  @override
  String get wavCleanupStateSavingRecording =>
      'Saving the recording. Try again shortly.';

  @override
  String get wavCleanupStateScanFailed =>
      'Couldn’t read the local recordings folder. Try again shortly.';

  @override
  String get wavCleanupStateOpusProbeFailed =>
      'Opus check failed; the WAV was kept.';

  @override
  String get wavCleanupStateDeviceDeleteClaimed =>
      'Device deletion is unconfirmed; not cleaning up yet.';

  @override
  String get wavCleanupStateSkipBlocked =>
      'Cleanup isn’t allowed in the current state.';

  @override
  String get wavCleanupStateSkipNotUniquePair => 'Not a single WAV + Opus pair';

  @override
  String get wavCleanupStateSkipNotCatalogPath =>
      'Not the current local recording path';

  @override
  String get wavCleanupStateSkipOpusUnverified => 'Opus couldn’t be verified';

  @override
  String get wavCleanupStateSkipWavHeaderMismatch =>
      'WAV header doesn’t match the Opus';

  @override
  String get wavCleanupStateSkipWavSizeMismatch =>
      'WAV and Opus sizes don’t match';

  @override
  String get wavCleanupStateSkipOpusNewer => 'Opus is newer than the WAV';

  @override
  String get wavCleanupStateSkipChanged => 'The file changed';

  @override
  String get localLibraryTranscriptStoreUnreadable =>
      'Couldn’t read the transcript library; stopped saving.';

  @override
  String get localLibraryTempFileCreateFailed =>
      'Couldn’t create a temporary file';

  @override
  String get healthStarting => 'Bridge starting';

  @override
  String get healthNextStepWaitStart =>
      'Wait for the bridge to start, then try again';

  @override
  String get healthNextStepWaitAutoRetry =>
      'Wait for an automatic retry, or check the bridge log';

  @override
  String get healthNextStepReinstallDriver =>
      'Reinstall the driver and try again';

  @override
  String get healthNextStepCheckPort =>
      'Make sure port 17890 is free, then try again';

  @override
  String get healthNextStepReleasePort => 'Free port 17890 and try again';

  @override
  String get healthNextStepTcpBindFailed => 'Free port 17890 and retry';

  @override
  String get healthNextStepCheckMic =>
      'Check microphone permission and try again';

  @override
  String get healthNextStepWaitAutoRecover =>
      'Wait for the bridge to recover, or check the bridge log';

  @override
  String get healthNextStepReinstallApp => 'Reinstall the app';

  @override
  String get healthReasonEngineNotReady => 'Audio engine not ready';

  @override
  String get healthReasonTcpNotReady => 'Audio channel not connected';

  @override
  String get healthReasonReadbackNotReady => 'Readback not ready';

  @override
  String get healthReasonTcpBindFailed =>
      'Cannot listen on port 17890; retrying';

  @override
  String healthDetailDriverMissing(String name) {
    return 'Virtual sound card $name not found. Check the driver.';
  }

  @override
  String healthDetailDeviceIdFailed(String name) {
    return 'Couldn’t bind virtual sound card $name. Reinstall the driver.';
  }

  @override
  String get healthDetailEngineStartFailed =>
      'Audio engine failed to start; retrying';

  @override
  String get healthDetailEngineRestartFailed =>
      'Audio engine restart failed; retrying';

  @override
  String get healthDetailEngineRecovered => 'Audio engine recovered';

  @override
  String get healthDetailSpawnFailed =>
      'Bridge process failed to start; retrying';

  @override
  String get healthDetailNotBundled =>
      'Built-in bridge helper not found. Reinstall the app.';

  @override
  String get healthDetailHelperExited => 'Bridge process exited; retrying';

  @override
  String get healthDetailTcpConnectFailed =>
      'Couldn’t connect to the app’s audio channel. Check whether the port is in use.';

  @override
  String get healthDetailTcpBindFailed =>
      'Cannot listen on the app’s audio port 17890; retrying automatically';

  @override
  String get healthDetailMonitorIssue =>
      'Readback not ready. Check microphone permission.';

  @override
  String get healthDetailReadbackOk => 'Readback OK';

  @override
  String get healthDetailMonitorInterrupted =>
      'Readback interrupted; recovering';

  @override
  String get healthDetailOutputSilent =>
      'No virtual microphone output detected; recovering';

  @override
  String get healthDetailOutputReady => 'Output device ready';

  @override
  String get healthDetailReadbackIdle => 'Readback idle';

  @override
  String get healthMicPermissionDetail =>
      'Microphone permission not granted. Silence detection is off. Allow D3200 Bridge to use the microphone in System Settings.';

  @override
  String get healthMicPermissionReason =>
      'Microphone permission not granted; readback limited';

  @override
  String get healthMicPermissionNextStep =>
      'Allow microphone access in System Settings';

  @override
  String get healthRetryingSuffix => '(retrying)';

  @override
  String get healthLabelStarting => 'Starting';

  @override
  String get healthLabelFailed => 'Error';

  @override
  String get healthLabelNormalIdle => 'OK (idle)';

  @override
  String get healthLabelNormal => 'OK';

  @override
  String get healthLabelNormalLimited => 'OK (limited)';

  @override
  String get healthLabelNotReady => 'Not ready';

  @override
  String get healthAxisUnknown => 'Unconfirmed';

  @override
  String get healthAxisDegraded => 'Limited';

  @override
  String get healthAxisIdle => 'Idle';

  @override
  String healthAxisSummary(String engine, String link, String readback) {
    return 'Engine: $engine · Link: $link · Readback: $readback';
  }

  @override
  String get noticeRecordingDisconnectedTitle => 'Recording disconnected';

  @override
  String get noticeRecordingDisconnectedBody =>
      'The device disconnected. This recording has ended.';

  @override
  String get noticeLowBatteryTitle => 'Recorder battery low';

  @override
  String get noticeLowBatteryBody =>
      'Charge soon to avoid recording interruptions.';

  @override
  String get noticeBridgeUnhealthyTitle => 'Bridge not ready';

  @override
  String get noticeBridgeUnhealthyBody =>
      'The virtual microphone can’t output audio right now. Open Settings to see why.';

  @override
  String get noticeTranscriptionDoneTitle => 'Transcription complete';

  @override
  String get noticeTranscriptionDoneBody =>
      'The background transcription is ready. View it in the Library.';

  @override
  String get diagHeaderTitle => '# Diagnostics';

  @override
  String diagHeaderGeneratedAt(String time) {
    return '- Generated at: $time';
  }

  @override
  String diagHeaderSystem(String system) {
    return '- System: $system';
  }

  @override
  String diagHeaderLogLimit(int lines, int bytes) {
    return '- Log limit: $lines lines / $bytes bytes each';
  }

  @override
  String get diagSectionStartup => '## Startup timing';

  @override
  String get diagSectionAudioInput => '## Audio input';

  @override
  String get diagSectionBridgeLog => '## Bridge log';

  @override
  String get diagSectionAsrLog => '## ASR log';

  @override
  String get diagLogMissing => '(file not found)';

  @override
  String get diagLogEmpty => '(empty)';

  @override
  String get diagLogUnreadable => '(log unreadable)';

  @override
  String get diagStartupNoRecords => '(no [Startup] entries)';

  @override
  String get diagAudioSnapshotUnavailable =>
      '(audio input snapshot unavailable)';

  @override
  String get diagRedactedPassword => 'password=<redacted>';

  @override
  String diagWriteFailed(String error) {
    return 'Couldn’t write the diagnostics bundle: $error';
  }

  @override
  String get loginItemLabelEnabled => 'On';

  @override
  String get loginItemLabelRequiresApproval => 'Registered, needs approval';

  @override
  String get loginItemLabelNotRegistered => 'Off';

  @override
  String get loginItemLabelUnsupported => 'Not supported here';

  @override
  String get loginItemLabelError => 'Login item error';

  @override
  String get inputGuardPausedTitle => 'Default-input guard paused';

  @override
  String get inputGuardPausedBody =>
      'The default input kept switching, so auto switch-back is paused for 60 s. You can turn off “Stop headset mic takeover” in Settings.';

  @override
  String asrLocalTranscriptionDoneBody(String name, String elapsed) {
    return '$name completed ($elapsed)';
  }

  @override
  String asrLocalElapsedSeconds(int seconds) {
    return '$seconds s';
  }

  @override
  String asrLocalElapsedMinutesSeconds(int minutes, int seconds) {
    return '$minutes min $seconds s';
  }

  @override
  String get asrLocalDone => 'Transcript saved';

  @override
  String get asrLocalMissingOpus =>
      'Missing the original .opus (.ogg is only a playback copy)';

  @override
  String get asrLocalUnsupportedFormat => 'Unsupported file format';

  @override
  String get asrLocalNotWav => 'Not a recognizable WAV file';

  @override
  String get asrLocalUnsupportedWav =>
      'Unsupported WAV format (PCM16 mono at 16 kHz or 48 kHz is required)';

  @override
  String get asrLocalWavNoAudio => 'The WAV file has no audio data';

  @override
  String get asrLocalRawOpusRequired => 'Raw Opus frames are required';

  @override
  String get asrLocalOpusDecodeFailed => 'Opus decoding failed';

  @override
  String get asrLocalFileChanged => 'The file changed during transcription';

  @override
  String get asrLocalFileUnreadable => 'The recording file could not be read';

  @override
  String get asrSecretBackendKeychain => 'macOS Keychain';

  @override
  String get asrSecretBackendFile => '0600 file in app container';

  @override
  String get asrSecretBackendMemory => 'Process memory for this run';

  @override
  String get asrSecretBackendFallback => 'key backend';

  @override
  String get asrSecretKeychainOnlyMacos =>
      'Keychain is only available on macOS';

  @override
  String get asrSecretKeychainUnavailable => 'Keychain unavailable';

  @override
  String asrSecretKeychainUnavailableStatus(int status) {
    return 'Keychain unavailable (OSStatus $status)';
  }

  @override
  String get asrSecretKeychainProbeTimeout => 'Keychain probe timed out (3 s)';

  @override
  String get asrSecretKeychainChannelMissing =>
      'Keychain channel is not registered';

  @override
  String get asrSecretKeychainProbeFailed => 'Keychain probe failed';

  @override
  String asrSecretKeychainProbeFailedWithError(String error) {
    return 'Keychain probe failed: $error';
  }

  @override
  String get asrSecretFileChmodFailed =>
      'Couldn’t set the app container key file to 0600';

  @override
  String asrSecretFileUnavailable(String error) {
    return 'App container key file unavailable: $error';
  }

  @override
  String get asrSecretKeyStateUnconfirmed =>
      'API Key status is unconfirmed. Save the settings again.';

  @override
  String get asrSecretPendingSaveRequiresKey =>
      'The last ASR save didn’t finish. Enter the API Key again or clear it, then try again.';

  @override
  String get asrSecretKeySaveUnconfirmed =>
      'API Key save status is unconfirmed. Try again.';

  @override
  String get asrErrorJournalClearFailed =>
      'Settings were saved, but the save status couldn’t be cleared. Try again.';

  @override
  String get asrSecretClearTargetUnknown =>
      'Couldn’t confirm which key backend to clear. Enter the API Key again.';

  @override
  String get asrHealthNotConfigured => 'ASR service URL is not configured';

  @override
  String get asrHealthInvalidUrl =>
      'Invalid ASR service URL (only http/https/ws/wss are supported)';

  @override
  String get asrTestBusy => 'A test is already running. Wait for it to finish.';

  @override
  String get asrErrorInvalidUrl =>
      'Invalid service URL: only http/https/ws/wss are supported, and it can’t contain credentials, query parameters, or fragments.';

  @override
  String get asrTestNewAddressNeedsKey =>
      'This is a new address that hasn’t been saved: enter that service’s API Key (a saved key is never sent to other addresses).';

  @override
  String get asrTestRequestFailed =>
      'ASR service request failed. Check the service URL and network.';

  @override
  String get asrTestEmptyText =>
      'The service returned 200, but no recognizable text.';

  @override
  String get asrTestNotText =>
      'The service returned 200, but the content isn’t transcription text (it may be an error message). Check the service URL and model.';

  @override
  String get asrTestSuccess =>
      'The service accepted the upload and returned text; this proves batch upload can transcribe, but streaming still needs verification with a real recording.';

  @override
  String asrTestAuthFailed(String status) {
    return 'Authentication failed (HTTP $status): check that the API Key belongs to this service.';
  }

  @override
  String get asrTestHttp400 =>
      'HTTP 400: model name or parameters were rejected. Check the model, language, and audio format.';

  @override
  String get asrTestHttp404 =>
      'HTTP 404: the endpoint doesn’t exist. Enter the service root URL without /v1.';

  @override
  String get asrTestHttp413 =>
      'HTTP 413: the service rejected the test audio size.';

  @override
  String get asrTestHttp415 =>
      'HTTP 415: the service doesn’t accept WAV uploads.';

  @override
  String get asrTestHttp422 =>
      'HTTP 422: request parameters were rejected. Check the model and language.';

  @override
  String get asrTestHttp429 =>
      'HTTP 429: the request was rate-limited. Try again later.';

  @override
  String asrTestHttpServerError(int code) {
    return 'HTTP $code: server internal error. Check the service log.';
  }

  @override
  String asrTestHttpRejected(String code) {
    return 'HTTP $code: the service rejected this upload.';
  }

  @override
  String asrTestTimeout(int timeoutMs) {
    return 'Request timed out ($timeoutMs ms): the service didn’t respond, or the model is slow to load for the first time.';
  }

  @override
  String asrErrorInvalidKeyNotSaved(String message) {
    return '$message; settings were not saved.';
  }

  @override
  String asrSecretUnsupportedBackend(String backend) {
    return 'Unsupported API Key storage ($backend). Enter the API Key again.';
  }

  @override
  String asrSecretUnsupportedBackendClear(String backend) {
    return 'Unsupported API Key storage ($backend); it can’t be cleared. Enter the API Key again.';
  }

  @override
  String asrSecretUnsupportedBackendSettings(String backend) {
    return 'Unsupported API Key storage ($backend). Enter the API Key again in Settings.';
  }

  @override
  String get asrSecretJournalMarkFailed =>
      'Couldn’t record the API Key save status, so the settings were not saved. Try again.';

  @override
  String asrErrorSaveFailedPending(String error, String pending) {
    return 'Couldn’t save the settings: $error; $pending';
  }

  @override
  String asrErrorSaveFailed(String error) {
    return 'Couldn’t save the settings: $error. Try again.';
  }

  @override
  String asrErrorSaveFailedJournal(String error) {
    return 'Couldn’t save the settings: $error; the save status couldn’t be cleared. Try again.';
  }

  @override
  String get asrServiceSavedKeyFile =>
      'Saved. The Keychain is unavailable, so the API Key was saved to a 0600 file in the app container (readable only by the current user). You won’t need to enter it again after a restart.';

  @override
  String get asrServiceSavedKeyMemory =>
      'Saved. The Keychain and container file are both unavailable, so the API Key is kept only in memory for this run. You’ll need to enter it again after a restart.';

  @override
  String get asrServiceSavedKeyKeychain =>
      'Saved. The API Key is stored in the Keychain.';

  @override
  String asrServiceSavedKeyCleared(String backend) {
    return 'Saved. The API Key was cleared ($backend).';
  }

  @override
  String get asrServiceSaved => 'Saved.';

  @override
  String get asrServiceSavedNeedsUrl =>
      'Saved. Enter a service URL to enable live transcription.';

  @override
  String get asrHealthChecking => 'Checking the ASR service…';

  @override
  String asrHealthAvailable(String transport) {
    return 'ASR service available ($transport)';
  }

  @override
  String asrHealthCheckFailed(String error) {
    return 'ASR service check failed: $error';
  }

  @override
  String get asrHealthConnecting => 'Connecting to the ASR service…';

  @override
  String get asrHealthStreamInterruptedBatch =>
      'The streaming session was interrupted; later recordings will use batch mode';

  @override
  String asrHealthAuthFailedHttp(int status) {
    return 'ASR service authentication failed (HTTP $status)';
  }

  @override
  String get asrHealthNoResponse => 'no response';

  @override
  String asrHealthUnavailableWithReason(String reason) {
    return 'ASR service unavailable ($reason)';
  }

  @override
  String asrHealthReasonsJoin(String first, String second) {
    return '$first; $second';
  }

  @override
  String get asrHealthBatchNote =>
      'Batch mode only verifies connectivity and authentication, not upload transcription';

  @override
  String get asrHealthStreamProbeSkipped =>
      'Recording in progress; skipping the WebSocket probe. Streaming is not verified';

  @override
  String asrHealthWsAuthFailed(String status) {
    return 'ASR WebSocket authentication failed (HTTP $status); check the API Key or switch to batch mode';
  }

  @override
  String asrSecretUnavailableMemory(String backend) {
    return 'API Key unavailable ($backend): the key only exists in process memory and was lost on restart. Enter it again in Settings.';
  }

  @override
  String asrSecretUnavailableWithReason(String backend, String reason) {
    return 'API Key unavailable ($backend: $reason). Enter it again in Settings.';
  }

  @override
  String asrSecretUnavailable(String backend) {
    return 'API Key unavailable ($backend). Enter it again in Settings.';
  }

  @override
  String get asrSecretProbeUnavailable => 'unavailable';

  @override
  String asrSecretProbeReasonWithStatus(String reason, int status) {
    return '$reason (OSStatus $status)';
  }

  @override
  String asrHealthReady(String transport) {
    return 'ASR service is ready ($transport)';
  }

  @override
  String get asrHealthStreamFallbackBatch =>
      'Streaming unavailable; switched to batch mode';

  @override
  String get asrHealthStopped => 'Live transcription stopped';

  @override
  String get asrHealthNotEnabled => 'Live transcription is off';

  @override
  String get asrHealthReconnecting =>
      'Configuration updated; reconnecting to the ASR service…';

  @override
  String asrHealthStreamDowngraded(String message) {
    return 'Streaming unavailable ($message); switched to batch. Batch upload transcription is not verified yet';
  }

  @override
  String asrHealthWsHandshakeFallback(String message) {
    return 'ASR WebSocket handshake failed: $message; the service may only offer a batch endpoint. Switch to batch mode';
  }

  @override
  String asrHealthAuthFailedCode(String code) {
    return 'ASR authentication failed ($code)';
  }

  @override
  String asrHealthReconnectExhausted(int attempts) {
    return 'ASR connection lost; reconnect failed $attempts times';
  }

  @override
  String asrHealthReconnectingAttempt(int attempt, int maxAttempts) {
    return 'ASR connection lost; reconnecting ($attempt/$maxAttempts)…';
  }

  @override
  String get asrSecretInvalidKeyFormat =>
      'Invalid API Key format: it can’t contain spaces, line breaks, or non-ASCII characters. Enter it again.';

  @override
  String get asrSecretInvalidStoredKey =>
      'The saved API Key is invalid: it contains characters that can’t be used in a request header. Enter the API Key again.';

  @override
  String get asrErrorTimeoutOpen => 'ASR service connection timed out';

  @override
  String get asrErrorTimeoutRequest => 'ASR batch request timed out';

  @override
  String get asrErrorTimeoutResponse => 'ASR service response timed out';

  @override
  String get asrErrorTimeoutBody => 'ASR service response read timed out';

  @override
  String asrErrorBatchHttpStatus(int status) {
    return 'ASR batch request returned HTTP $status';
  }

  @override
  String get asrErrorHttpClientClosed => 'The ASR HTTP client is closed';

  @override
  String get asrErrorResponseTooLarge => 'ASR service response is too large';

  @override
  String get asrErrorResponseClosedEarly =>
      'Failed to read the ASR service response: the connection closed early';

  @override
  String asrErrorConnectFailed(String error) {
    return 'Couldn’t connect to the ASR service: $error';
  }

  @override
  String asrErrorCannotConnect(String error) {
    return 'Can’t connect to the ASR service: $error';
  }

  @override
  String asrErrorHttpError(String error) {
    return 'ASR service HTTP error: $error';
  }

  @override
  String asrErrorBatchRequestFailed(String error) {
    return 'ASR batch request failed: $error';
  }

  @override
  String asrErrorResponseFailed(String error) {
    return 'ASR service response failed: $error';
  }

  @override
  String asrErrorResponseInterrupted(String error) {
    return 'ASR service response interrupted: $error';
  }

  @override
  String asrErrorResponseReadFailed(String error) {
    return 'Failed to read the ASR service response: $error';
  }

  @override
  String asrErrorWsHandshakeHttp(int code) {
    return 'ASR WebSocket handshake returned HTTP $code';
  }

  @override
  String get asrErrorWsHandshakeTimeout => 'ASR WebSocket handshake timed out';

  @override
  String asrErrorWsCannotConnect(String error) {
    return 'Can’t connect to the ASR WebSocket: $error';
  }

  @override
  String asrErrorWsHandshakeFailed(String error) {
    return 'ASR WebSocket handshake failed: $error';
  }

  @override
  String get bleErrorGeneric => 'BLE connection lost. Reconnect.';

  @override
  String get bleErrorRetryAction => 'Try again or reconnect.';

  @override
  String get bleErrorUnsupported =>
      'This device doesn’t support Bluetooth Low Energy (BLE).';

  @override
  String get bleErrorPermissionDeniedMacos =>
      'D3200 Bridge doesn’t have Bluetooth permission.\nSystem Settings → Privacy & Security → Bluetooth → enable this app, then try again.';

  @override
  String get bleErrorPermissionDenied =>
      'Bluetooth permission was denied. Allow D3200 Bridge to use Bluetooth, then try again.';

  @override
  String get bleErrorUnavailable => 'Bluetooth isn’t available on this device.';

  @override
  String get bleErrorAdapterOff =>
      'Bluetooth seems to be off.\nTurn Bluetooth on in Control Center, then scan again.\nIf it’s still stuck, quit the app and reopen it (macOS permission prompt).';

  @override
  String bleErrorNotReady(String state) {
    return 'Bluetooth isn’t ready (state: $state).';
  }

  @override
  String get bleErrorConnectCancelled => 'Connection cancelled';

  @override
  String get bleErrorConnectInProgress =>
      'Connection in progress. Please wait.';

  @override
  String get bleErrorGattDisconnected =>
      'Connection dropped while setting up GATT.\nKeep the recorder near the Mac and awake, then retry.\nTip: close other apps using the device (such as Feishu) first.';

  @override
  String get bleErrorConnectTimeout =>
      'Connection timed out. Move closer to the device and try again.';

  @override
  String bleErrorWriteExportFailed(String error) {
    return 'Couldn’t write the BLE export: $error';
  }

  @override
  String bleErrorDecryptUnavailable(int fileId) {
    return 'Couldn’t decrypt file $fileId data (file key unavailable). Download abandoned.';
  }

  @override
  String bleErrorSliceDecryptFailed(int seq, int fileId) {
    return 'Couldn’t decrypt slice $seq (file $fileId). Download abandoned.';
  }

  @override
  String bleErrorPlaintextFrameInvalid(int seq) {
    return 'The device returned unencrypted data, but slice $seq isn’t a plaintext audio frame. Download abandoned.';
  }

  @override
  String bleErrorSliceConflict(int seq, int fileId) {
    return 'Slice $seq doesn’t match the data already received for file $fileId. Download abandoned.';
  }

  @override
  String bleErrorMissingFileHead(int fileId) {
    return 'The device didn’t return a file header for file $fileId. Download abandoned.';
  }

  @override
  String bleErrorNoFileHead(int fileId) {
    return 'No file header received for file $fileId.';
  }

  @override
  String bleErrorUnexpectedFile(int headId, int requestedId) {
    return 'The device returned data for a different file ($headId) instead of $requestedId. Try again after recording ends.';
  }

  @override
  String get bleErrorPublishFailed =>
      'Couldn’t save the recording file; the existing file was left untouched. Try again.';

  @override
  String get bleErrorChannelClosed => 'The write channel is closed';

  @override
  String realtimeReceiving(String kb) {
    return 'Receiving live · $kb KB';
  }

  @override
  String get realtimeTransferring => 'Live transfer in progress…';

  @override
  String get realtimeStartFailed => 'Couldn’t start live transfer';

  @override
  String get realtimeRequestRejected =>
      'The device rejected the live transfer request';

  @override
  String get realtimeFileIncomplete => 'Live recording is incomplete';

  @override
  String get realtimeTakeSuperseded =>
      'Live recording was replaced by a new recording';

  @override
  String get realtimeReceivePaused => 'Receiving paused';

  @override
  String get realtimeFileSaved => 'Live recording saved';

  @override
  String realtimeQuarantineFailed(String path) {
    return 'Couldn’t quarantine the previous recording file $path';
  }

  @override
  String get realtimeQuarantineTargetExists =>
      'Quarantine target already exists';

  @override
  String get wifiErrorSoftApTimeout =>
      'The device hotspot isn’t ready. Start the export again.';

  @override
  String get wifiErrorLinkLost =>
      'Disconnected from the device before the export finished. Make sure the device hotspot is still reachable, then export again.';

  @override
  String get wifiErrorGeneric =>
      'Export failed. Keep the device near the Mac and export again.';

  @override
  String get wifiErrorTimeout =>
      'Export timed out. Make sure the device hotspot is still reachable, then export again.';

  @override
  String get wifiErrorWebSocket =>
      'Couldn’t connect to the device hotspot, so the export didn’t start. Make sure you’ve joined the device hotspot, then export again.';

  @override
  String get wifiErrorRejected =>
      'The device rejected the Wi-Fi configuration. Start the export again.';

  @override
  String get wifiErrorSelfHealAction =>
      'Keep the device near the Mac and export again.';

  @override
  String get wifiErrorExportCancelled => 'Wi-Fi export cancelled';

  @override
  String get wifiErrorNoConfig =>
      'The device didn’t return a Wi-Fi configuration';

  @override
  String get wifiErrorPublishFailed =>
      'Couldn’t save the recording file; the existing file was left untouched. Try again.';

  @override
  String get wifiProgressOpeningSoftAp => 'Starting device SoftAP…';

  @override
  String get wifiProgressStartingHotspot => 'Starting device hotspot…';

  @override
  String wifiProgressJoinHotspot(String ssid) {
    return 'Device hotspot ready. Join “$ssid”';
  }

  @override
  String get wifiProgressHotspotTimeout => 'Device hotspot timed out';

  @override
  String wifiProgressConnectingWs(String endpoint) {
    return 'Connecting to WebSocket $endpoint…';
  }

  @override
  String wifiProgressConnectingWsAttempt(String endpoint, int attempt) {
    return 'Connecting to WebSocket $endpoint… ($attempt/3)';
  }

  @override
  String get wifiProgressNoFilesSaved => 'No files saved';

  @override
  String wifiProgressExportedCount(int count) {
    return 'Exported files: $count';
  }

  @override
  String wifiProgressSavedFile(String name) {
    return 'Saved $name';
  }

  @override
  String wifiProgressTransferring(String title) {
    return 'Transferring $title…';
  }

  @override
  String wifiProgressAutoJoining(String ssid) {
    return 'Joining device hotspot “$ssid” automatically…';
  }

  @override
  String wifiProgressAutoJoinFailed(String ssid) {
    return 'Couldn’t join the device hotspot automatically. Join “$ssid” manually.';
  }

  @override
  String wifiProgressAutoJoined(String ssid) {
    return 'Connected to device hotspot “$ssid”';
  }

  @override
  String get wifiSheetJoiningHotspot => 'Connecting to the device hotspot…';

  @override
  String get wifiSheetOneClickNotice =>
      'During the export this Mac temporarily joins the device hotspot and has no internet access. It disconnects and restores your network afterwards.';

  @override
  String get wifiSheetSwitchToManual => 'Join manually instead';

  @override
  String get wifiSheetLeavingHotspot =>
      'Export done. Disconnecting from the hotspot and restoring your network…';

  @override
  String get wifiSheetNetworkRestored => 'Your network has been restored';

  @override
  String get wifiSheetNetworkLeftHotspot =>
      'Disconnected from the device hotspot';

  @override
  String get wifiSheetNetworkAttention =>
      'This Mac is still connected to the device hotspot';

  @override
  String get wifiSheetNetworkAttentionRestore =>
      'Disconnected from the device hotspot, but your previous network could not be confirmed as restored';

  @override
  String get wifiStartupRecoveryRestoredNotice =>
      'An interrupted Wi-Fi export was detected. The device hotspot was disconnected and your previous network was restored.';

  @override
  String get wifiStartupRecoveryLeftNotice =>
      'An interrupted Wi-Fi export was detected. The device hotspot was disconnected.';

  @override
  String get wifiSheetRetryLeave => 'Try again';

  @override
  String get wifiSheetRetryAutoJoin => 'Retry automatic connection';

  @override
  String get wifiProgressAutoJoinAdminRequired =>
      'Administrator authorization is required to join automatically. Join manually and open Wi-Fi Settings.';

  @override
  String get wifiProgressAutoJoinWifiOff =>
      'Wi-Fi is off. Turn it on, then join the device hotspot manually.';

  @override
  String wifiErrorDecryptUnavailable(int fileId) {
    return 'Couldn’t decrypt file $fileId data (file key unavailable). Export abandoned.';
  }

  @override
  String get wifiErrorNoFileHead =>
      'No file header received, so encryption status couldn’t be confirmed. Export abandoned.';

  @override
  String wifiErrorSliceDecryptFailed(String fileId) {
    return 'Couldn’t decrypt slices for file $fileId. Export abandoned.';
  }

  @override
  String get wifiErrorDataNotDecrypted =>
      'File data wasn’t decrypted (no usable file key). Export abandoned.';

  @override
  String wifiErrorSliceOutOfRange(int seq, int expectedFrames) {
    return 'Slice $seq exceeds the file length ($expectedFrames frames). Export abandoned.';
  }

  @override
  String wifiErrorSliceConflict(int seq) {
    return 'Slice $seq doesn’t match the data already received. Export abandoned.';
  }

  @override
  String wifiErrorSliceSequence(int expected, int seq) {
    return 'Slice sequence isn’t contiguous (expected $expected, got $seq). Export abandoned.';
  }

  @override
  String wifiErrorFileNotFound(int fileId) {
    return 'File $fileId wasn’t found on the device';
  }

  @override
  String wifiErrorNoFileData(int fileId, String ssid) {
    return 'No data received for file $fileId. Make sure you’ve joined SoftAP $ssid.';
  }

  @override
  String wifiErrorUnknownLength(int fileId) {
    return 'Couldn’t confirm the length of file $fileId (neither the manifest nor the file header gave a size). Export abandoned.';
  }

  @override
  String wifiErrorIncompleteFile(
    int fileId,
    int received,
    int expected,
    int frames,
    int expectedFrames,
  ) {
    return 'Incomplete file $fileId ($received/$expected bytes, $frames/$expectedFrames frames). Export abandoned.';
  }

  @override
  String wifiErrorIncompleteFileBytes(int fileId, int received, int expected) {
    return 'Incomplete file $fileId ($received/$expected bytes). Export abandoned.';
  }

  @override
  String get profileFarDescription =>
      'Device on a desk or across the room; strong AGC, noise gate, slight presence boost';

  @override
  String get profileShirtDescription =>
      'Clipped to a collar or chest, about 15-30 cm from the mouth; cuts clothing rumble, moderate AGC';

  @override
  String get profileCloseDescription =>
      'Mic facing the mouth within 10 cm; attenuation-first with plosive limiting';

  @override
  String get profileOffDescription =>
      'Turns off software sound-field processing and outputs the raw decoded audio';

  @override
  String audioErrorFileMissing(String path) {
    return 'File not found: $path';
  }

  @override
  String get audioErrorEmptyFile => 'File is empty';

  @override
  String get audioErrorPlayableInvalid => 'Generated playable file is invalid';

  @override
  String get audioErrorSourceChanged => 'The source file changed. Try again.';

  @override
  String get audioErrorNoAudioData => 'No audio data';

  @override
  String get audioErrorRawEncrypted => 'Encrypted raw file can’t be converted';

  @override
  String firmwarePassiveBindingKey(String version) {
    return 'Firmware $version may require binding-key authentication (0B/8B), which this build doesn’t implement; bind, unbind, and device recordings may be refused.';
  }

  @override
  String firmwarePassiveNewer(String version, String baseline) {
    return 'Firmware $version is newer than the verified $baseline; compatibility is untested. If connecting or loading recordings fails, it may be firmware-related.';
  }

  @override
  String firmwareShortBindingKey(String version) {
    return 'Firmware $version may need binding-key auth';
  }

  @override
  String firmwareShortNewer(String version) {
    return 'Firmware $version is newer than verified';
  }

  @override
  String firmwareClauseBindingKey(String version) {
    return '; Firmware $version may need binding-key auth';
  }

  @override
  String firmwareClauseNewer(String version) {
    return '; Firmware $version is newer than verified';
  }

  @override
  String get firmwareClauseUnknown => '; Device firmware version unknown';

  @override
  String protocolFileLabel(int fileId) {
    return 'File $fileId';
  }

  @override
  String get exportLabelEmpty => 'Enter a file name';

  @override
  String get exportLabelTooLong => 'File name can’t exceed 100 characters';

  @override
  String get exportLabelInvalidChars =>
      'File name can’t contain \\ / : * ? \" < > |';

  @override
  String get exportUnsupportedFormat => 'Unsupported file format';

  @override
  String get settingsAsrAddProfile => 'Add service';

  @override
  String get settingsAsrProfileLabel => 'Name';

  @override
  String get settingsAsrProfileLabelHint => 'e.g. My transcription service';

  @override
  String get settingsAsrProviderLabel => 'Provider';

  @override
  String get settingsAsrProviderOpenAi => 'OpenAI-compatible';

  @override
  String get settingsAsrProviderInference => 'Native /inference';

  @override
  String get settingsAsrProviderDoubao => 'Volcengine Doubao';

  @override
  String get settingsAsrProviderXfyunIat => 'iFlytek Dictation';

  @override
  String get settingsAsrProviderXfyunLfasr => 'iFlytek File Transcription';

  @override
  String get settingsAsrProviderSiliconflow => 'SiliconFlow';

  @override
  String get settingsAsrProviderTogether => 'Together';

  @override
  String get settingsAsrProviderMistral => 'Mistral';

  @override
  String get settingsAsrProviderGroq => 'Groq';

  @override
  String get settingsAsrProviderCustom => 'Custom';

  @override
  String get settingsAsrProviderXfyunRtasr => 'iFlytek Realtime';

  @override
  String get settingsAsrProfileEditTooltip => 'Edit';

  @override
  String get settingsAsrProfileDeleteTooltip => 'Delete';

  @override
  String get settingsAsrProfileTestTooltip => 'Send test audio';

  @override
  String get settingsAsrSecretKey => 'API Key';

  @override
  String get settingsAsrSecretAppId => 'App ID';

  @override
  String get settingsAsrSecretApiSecret => 'APISecret';

  @override
  String get settingsAsrSecretAccessToken => 'Access Token';

  @override
  String get settingsAsrSecretHint => 'Leave blank to keep current';

  @override
  String get settingsAsrSecretHintNew => 'Enter credentials';

  @override
  String get settingsAsrSecretStored => 'Saved (leave blank to keep)';

  @override
  String get settingsAsrOptionResourceId => 'Resource ID';

  @override
  String get settingsAsrOptionAuthMode => 'Auth mode';

  @override
  String get settingsAsrOptionAuthModeAppKey => 'App ID + Access Token';

  @override
  String get settingsAsrOptionAuthModeSingle => 'Single key';

  @override
  String get settingsAsrOptionFileMode => 'File mode';

  @override
  String get settingsAsrOptionFileModeAuto => 'Auto (dictation up to 55 s)';

  @override
  String get settingsAsrOptionFileModeIat => 'Dictation';

  @override
  String get settingsAsrOptionFileModeLfasr => 'File transcription';

  @override
  String get settingsAsrOptionFieldProfile => 'Field profile';

  @override
  String get settingsAsrOptionFieldProfileOpenAi => 'OpenAI standard';

  @override
  String get settingsAsrOptionFieldProfileMinimal => 'Minimal';

  @override
  String get settingsAsrOptionFieldProfileTogether => 'Together';

  @override
  String get settingsAsrOptionFieldProfileMistral => 'Mistral';

  @override
  String get settingsAsrStatusUnverified => 'Not verified';

  @override
  String get settingsAsrStatusCredentialMissing => 'Credentials missing';

  @override
  String get settingsAsrStatusVerified => 'Verified';

  @override
  String get settingsAsrStatusNotDownloaded => 'Model not downloaded';

  @override
  String get settingsAsrDeleteTitle => 'Delete this service?';

  @override
  String settingsAsrDeleteBody(String name) {
    return 'This removes $name and its saved credentials. Legacy key items migrated from older versions are kept. Recordings and transcripts are unaffected.';
  }

  @override
  String get settingsAsrDeleteConfirmAction => 'Delete';

  @override
  String get settingsAsrNoProfiles => 'No cloud or custom services yet';

  @override
  String get settingsAsrPrivacyPolicyLink => 'Privacy policy';

  @override
  String get settingsAsrLocalPrivacyNote =>
      'Local transcription keeps audio on this device; source, license, size, and checksum are shown before downloading a model.';

  @override
  String get settingsAsrLocalProfileLabel => 'Built-in local engine';

  @override
  String settingsAsrLocalEngineStatus(String state) {
    return 'Engine status: $state';
  }

  @override
  String get settingsAsrLocalEngineStateStopped => 'Stopped';

  @override
  String get settingsAsrLocalEngineStateStarting => 'Starting';

  @override
  String get settingsAsrLocalEngineStateReady => 'Ready';

  @override
  String get settingsAsrLocalEngineStateFailed => 'Failed';

  @override
  String get settingsAsrLocalReleaseNow => 'Release memory';

  @override
  String get settingsAsrLocalReleaseDone => 'Local engine memory released.';

  @override
  String get settingsAsrLocalRecommendedBadge => 'Recommended';

  @override
  String get settingsAsrLocalCurrentBadge => 'Current model';

  @override
  String get settingsAsrLocalTierDefault => 'Default (Chinese / mixed)';

  @override
  String get settingsAsrLocalTierFlagship => 'Flagship (Chinese / mixed)';

  @override
  String get settingsAsrLocalTierMultilingual => 'Multilingual';

  @override
  String get settingsAsrLocalModelUpgraded =>
      'The current local model is no longer supported. Choose Qwen3-ASR-0.6B or download a supported model.';

  @override
  String settingsAsrLocalFilesLine(int count) {
    return '$count files';
  }

  @override
  String settingsAsrLocalQuantSizeLine(String quant, String size) {
    return '$quant · $size';
  }

  @override
  String settingsAsrLocalLicenseLine(String license) {
    return 'License: $license';
  }

  @override
  String settingsAsrLocalMemoryLine(int mb) {
    return 'About $mb MiB RAM';
  }

  @override
  String settingsAsrLocalChecksumLine(String prefix) {
    return 'SHA-256 checksum $prefix';
  }

  @override
  String settingsAsrLocalSourceLine(String source) {
    return 'Source: $source';
  }

  @override
  String settingsAsrLocalMirrorLine(String url) {
    return 'Custom mirror: $url';
  }

  @override
  String settingsAsrLocalStatusDownloading(int percent) {
    return 'Downloading $percent%';
  }

  @override
  String get settingsAsrLocalStatusVerifying => 'Verifying';

  @override
  String get settingsAsrLocalStatusReady => 'Ready';

  @override
  String get settingsAsrLocalStatusFailed => 'Download failed';

  @override
  String get settingsAsrLocalActionDownload => 'Download';

  @override
  String get settingsAsrLocalActionResume => 'Resume';

  @override
  String get settingsAsrLocalActionDelete => 'Delete';

  @override
  String get settingsAsrLocalActionSetActive => 'Set active';

  @override
  String get settingsAsrLocalErrorInvalidModel =>
      'Invalid model information. Choose the model again.';

  @override
  String get settingsAsrLocalErrorInvalidSource => 'Invalid download source.';

  @override
  String get settingsAsrLocalErrorInvalidMirrorUrl =>
      'Invalid mirror URL. Enter a complete http or https URL.';

  @override
  String get settingsAsrLocalErrorNoSource =>
      'No download source is available.';

  @override
  String get settingsAsrLocalErrorDiskCheckFailed =>
      'Could not check free disk space.';

  @override
  String get settingsAsrLocalErrorInsufficientDiskSpace =>
      'Not enough free disk space. At least 1.2 times the model size is required.';

  @override
  String get settingsAsrLocalErrorNetwork =>
      'Network request failed. Check the network or proxy settings.';

  @override
  String get settingsAsrLocalErrorIo =>
      'Could not read or write the model file. Retry.';

  @override
  String settingsAsrLocalErrorHttpStatus(int code) {
    return 'Download failed (HTTP $code).';
  }

  @override
  String get settingsAsrLocalErrorContentLength =>
      'The server returned a file size that does not match the catalog.';

  @override
  String get settingsAsrLocalErrorSizeMismatch =>
      'The downloaded file size does not match the catalog.';

  @override
  String get settingsAsrLocalErrorChecksum =>
      'File checksum mismatch. Download again.';

  @override
  String get settingsAsrLocalErrorInvalidFile =>
      'The downloaded file format is not valid.';

  @override
  String get settingsAsrLocalErrorManifest =>
      'Could not write the model manifest.';

  @override
  String get settingsAsrLocalErrorProxy =>
      'The system proxy configuration is not supported (for example a PAC script or SOCKS), so automatic retry is unavailable. Use a custom mirror instead.';

  @override
  String get settingsAsrLocalErrorDelete =>
      'Could not delete the model. Retry.';

  @override
  String get settingsAsrLocalErrorGeneric => 'Download failed. Retry.';

  @override
  String get settingsAsrLocalPartialFailedSegment => '[transcription failed]';

  @override
  String get settingsAsrLocalPartialNotice =>
      'Some segments failed to transcribe; the result is incomplete.';

  @override
  String get settingsAsrLocalMirrorLabel => 'Mirror URL';

  @override
  String get settingsAsrLocalMirrorHint => 'https://example.com/file';

  @override
  String get settingsAsrLocalMirrorHelp =>
      'Optional. Leave blank for the official source. A custom mirror is still checked against the pinned checksum.';

  @override
  String get settingsAsrLocalIdleLabel => 'Idle timeout (s)';

  @override
  String settingsAsrLocalIdleRangeError(
    int minSeconds,
    int maxSeconds,
    int defaultSeconds,
  ) {
    return 'Idle timeout must be an integer from $minSeconds-$maxSeconds s (default $defaultSeconds)';
  }

  @override
  String get settingsAsrLocalContextLabel => 'Hotwords / context (optional)';

  @override
  String get settingsAsrLocalContextHint =>
      'For example: names, products, or domain terms';

  @override
  String get settingsAsrLocalContextHelp =>
      'Used by Qwen3-ASR models only; other models ignore it.';

  @override
  String get settingsAsrLocalSaveSettings => 'Save settings';

  @override
  String get settingsAsrLocalSettingsSaved => 'Local engine settings saved.';

  @override
  String settingsAsrLocalModelSelected(String name) {
    return 'Local model set to $name.';
  }

  @override
  String get settingsAsrLocalDeleteTitle => 'Delete this model?';

  @override
  String settingsAsrLocalDeleteBody(String name, String size) {
    return 'This removes $name ($size) and frees disk space. You will need to download it again later.';
  }

  @override
  String settingsAsrLocalDeleteInUseWarning(String name) {
    return 'The local engine uses $name. Switch models before transcribing again after deleting it.';
  }

  @override
  String settingsAsrLocalDeleted(String name) {
    return 'Deleted model $name.';
  }

  @override
  String get settingsAsrErrorAuth =>
      'Authentication failed. Check your credentials.';

  @override
  String get settingsAsrErrorNotEnabled =>
      'This service is not enabled for the app. Enable it in the provider console and retry.';

  @override
  String get settingsAsrErrorQuota =>
      'Quota exceeded or rate limited. Retry later.';

  @override
  String get settingsAsrErrorInvalidRequest =>
      'The request was rejected. Check the configuration and retry.';

  @override
  String get settingsAsrErrorNetwork =>
      'Could not reach the service. Check the network or endpoint.';

  @override
  String get settingsAsrErrorTimeout => 'Request timed out. Retry later.';

  @override
  String get settingsAsrErrorServer =>
      'The provider returned a server error. Retry later.';

  @override
  String get settingsAsrErrorEmptyAudio =>
      'The audio is empty or contains no recognizable speech.';

  @override
  String get settingsAsrErrorUnknown =>
      'The transcription service returned an unknown error.';

  @override
  String get settingsAsrErrorClockSkew =>
      'The system clock differs from the provider by more than 5 minutes. Correct the system time.';

  @override
  String get settingsAsrErrorInvalidAudio =>
      'The audio format is not supported. Check sample rate and encoding.';

  @override
  String get settingsAsrErrorKeepAudio =>
      'No audio arrived for 8 seconds. Keep sending audio continuously.';

  @override
  String get settingsAsrErrorAudioTooLong =>
      'The audio exceeds the single-request limit. Shorten it or split it and retry.';

  @override
  String get settingsAsrErrorAudioTooShort =>
      'The audio is too short to transcribe.';

  @override
  String get settingsAsrErrorIdleTimeout =>
      'The session timed out while idle. Retry.';

  @override
  String get settingsAsrErrorChunkTooLarge =>
      'The audio chunk is too large. Reduce the chunk size and retry.';

  @override
  String get settingsAsrErrorNotConfigured =>
      'Select or configure a transcription service first.';

  @override
  String get settingsAsrErrorLocalModelMissing =>
      'Download the selected local model first.';

  @override
  String get settingsAsrErrorLocalEngineUnavailable =>
      'Local transcription engine is unavailable. Retry.';

  @override
  String get settingsAsrErrorLocalEngineStartFailed =>
      'The local transcription engine failed to start.';

  @override
  String get settingsAsrErrorLocalTranscriptionIncomplete =>
      'Local transcription is incomplete; some audio was not transcribed.';

  @override
  String get settingsAsrFallbackIatNotice =>
      'File transcription is unavailable or out of quota, so segmented dictation was used instead.';

  @override
  String get settingsAsrProfileSaved => 'Service profile saved.';

  @override
  String get settingsAsrProfileCredentialMissing =>
      'Fill in the required credentials before saving.';

  @override
  String get settingsAsrProfileInvalidId => 'Invalid profile id.';

  @override
  String get settingsAsrProfileInvalidSecret =>
      'Invalid credentials: no spaces, newlines, or non-ASCII characters.';

  @override
  String get settingsAsrProfileNotFound =>
      'The profile does not exist or was deleted.';

  @override
  String settingsAsrProfileDeleteFailed(String error) {
    return 'Could not delete the profile: $error';
  }

  @override
  String get settingsAsrProfileUnsupportedSchema =>
      'This configuration was created by a newer app version and will not be modified.';

  @override
  String get settingsAsrProfileCorrupt =>
      'The configuration file is damaged; the original will be backed up before the first save.';

  @override
  String get settingsAsrProfileBlocked =>
      'A previous save is unconfirmed. Choose Retry save or Discard changes below.';

  @override
  String get settingsAsrProfileSecretSaveFailed =>
      'Could not save credentials. Retry.';

  @override
  String get settingsAsrProfileJournalFailed =>
      'Could not record the save state; nothing was saved. Retry.';

  @override
  String get settingsAsrProfileTestSuccess =>
      'The service accepted the test audio and returned text.';

  @override
  String settingsAsrProfileTestFailed(String error) {
    return 'Test failed: $error';
  }

  @override
  String get settingsAsrProfileSecretUnconfirmed =>
      'Credential state is unconfirmed. Save this service again.';

  @override
  String get settingsAsrErrorFileRealtimeOnly =>
      'Doubao file transcription failed. Only live recording transcription is supported for now.';

  @override
  String get settingsAsrErrorFileNotSupported =>
      'This service does not support local file transcription yet.';

  @override
  String get settingsAsrProfileDeleted => 'Service profile deleted.';

  @override
  String get settingsAsrProfileDiscarded => 'Unconfirmed changes discarded.';

  @override
  String get settingsAsrProfileBlockedRetry => 'Retry save';

  @override
  String get settingsAsrProfileBlockedDiscard => 'Discard changes';

  @override
  String get settingsAsrProfileNoPending => 'No pending save to retry.';

  @override
  String get settingsAsrProfileBaseUrlRequired =>
      'Enter the service URL before saving.';

  @override
  String get settingsAsrOptionNoAuth => 'No API Key required';

  @override
  String get settingsAsrProfileSelectTooltip => 'Select this service';

  @override
  String get settingsAsrProfileSelectedTooltip => 'Selected';

  @override
  String get asrHealthFailedNextStep =>
      'Check the configuration and use Recheck service, or send test audio to verify the service';

  @override
  String asrHealthFailedWithNextStep(String reason, String nextStep) {
    return '$reason. Next: $nextStep';
  }

  @override
  String get settingsAsrModeOff => 'Off';

  @override
  String get settingsAsrModeLocal => 'Local';

  @override
  String get settingsAsrModeCloud => 'Cloud';

  @override
  String get settingsAsrOffNote =>
      'Speech-to-text is off; saved transcripts stay intact. Switch to Local or Cloud anytime to re-enable.';

  @override
  String settingsAsrLocalDownloadRecommended(String model, String size) {
    return 'Download recommended model ($model, ~$size)';
  }

  @override
  String get settingsAsrLocalSwitchDefault => 'Use recommended model';

  @override
  String settingsAsrManageModels(int downloaded, int total) {
    return 'Manage models ($downloaded/$total downloaded)';
  }

  @override
  String get settingsAsrManageModelsTitle => 'Manage local models';

  @override
  String get settingsAsrAdvancedOptions => 'Advanced options';

  @override
  String get settingsAsrAdvancedSettings => 'Advanced settings';

  @override
  String get settingsAsrLocalSelectModelHint => 'Choose a downloaded model';

  @override
  String get settingsAsrProviderBailian => 'Alibaba Bailian';

  @override
  String get settingsAsrUnsupportedProfile =>
      'Unsupported legacy service (can be deleted)';

  @override
  String get settingsAsrEditProfileTitle => 'Edit service';

  @override
  String settingsAsrPrivacyShort(String host) {
    return 'Audio is sent to $host during transcription;';
  }

  @override
  String get settingsAsrAutoSubtitle =>
      'Auto-transcribe when on; transcribe manually in Library when off. Keep off for Typeless to save power/quota.';

  @override
  String get settingsAsrAutoNoLocalModel =>
      'Download a local model before enabling auto-transcription';

  @override
  String get settingsAsrAutoCredentialMissing =>
      'Complete the service credentials before enabling auto-transcription';

  @override
  String get detailShowTimestamps => 'Show timestamps';

  @override
  String get detailHideTimestamps => 'Hide timestamps';

  @override
  String get detailCopyTimestamped => 'Copy with timestamps';

  @override
  String get detailCopiedTimestamped => 'Copied with timestamps';

  @override
  String settingsAsrManageHotwords(int enabled) {
    return 'Manage hotword dictionary ($enabled enabled)';
  }

  @override
  String get hotwordsDialogTitle => 'Manage hotword dictionary';

  @override
  String hotwordsBudgetLabel(int used, int max) {
    return '$used / $max bytes used';
  }

  @override
  String hotwordsOverLimitNotice(int dropped) {
    return 'Over the 2048-byte limit: $dropped hotwords will not be sent.';
  }

  @override
  String get hotwordsModelNote =>
      'Only Qwen3-ASR models use the hotword dictionary; other models ignore it.';

  @override
  String get hotwordsSearchHint => 'Search hotwords or notes';

  @override
  String get hotwordsAddTermLabel => 'Hotword';

  @override
  String get hotwordsAddTermHint => 'Enter a name or term to boost recognition';

  @override
  String get hotwordsAddNoteLabel => 'Note (optional)';

  @override
  String get hotwordsAddNoteHint => 'Usage or description';

  @override
  String get hotwordsAddAction => 'Add';

  @override
  String get hotwordsBulkLabel => 'Bulk paste (one hotword per line)';

  @override
  String get hotwordsBulkHint => 'One hotword per line';

  @override
  String get hotwordsBulkAction => 'Add all';

  @override
  String hotwordsBulkAdded(int count) {
    return 'Added $count hotwords';
  }

  @override
  String get hotwordsEditAction => 'Edit';

  @override
  String get hotwordsDeleteAction => 'Delete';

  @override
  String get hotwordsSaveAction => 'Save';

  @override
  String get hotwordsImportCsv => 'Import CSV';

  @override
  String get hotwordsExportCsv => 'Export CSV';

  @override
  String get hotwordsExportTemplateCsv => 'Export CSV template';

  @override
  String get hotwordsTemplateExported => 'CSV template exported';

  @override
  String hotwordsImported(int added, int updated, int skipped, int invalid) {
    return 'Import complete: $added added, $updated updated, $skipped skipped, $invalid invalid';
  }

  @override
  String get hotwordsExported => 'CSV file exported';

  @override
  String get hotwordsExportFailed => 'Failed to export CSV';

  @override
  String get hotwordsImportFailed => 'Failed to read CSV';

  @override
  String get hotwordsSaveFailed => 'Failed to save hotwords';

  @override
  String get hotwordsEmpty => 'No hotwords yet. Add one or import a CSV.';

  @override
  String get hotwordsNoResults => 'No matching hotwords';

  @override
  String get hotwordsTermRequired => 'Enter a hotword';

  @override
  String get hotwordsDuplicate => 'Hotword already exists';

  @override
  String get hotwordsBulkEmpty => 'Enter at least one hotword';

  @override
  String get settingsAsrLocalDownloadSourceLabel => 'Download source';

  @override
  String get settingsAsrLocalDownloadSourceAuto => 'Auto (fallback)';

  @override
  String get settingsAsrLocalDownloadSourceModelScope => 'ModelScope';

  @override
  String get settingsAsrLocalDownloadSourceHuggingFace => 'Hugging Face';

  @override
  String get settingsAsrLocalDownloadSourceMirror => 'Custom mirror';

  @override
  String get settingsAsrLocalDownloadSourceAutoHint =>
      'Automatically picks ModelScope or Hugging Face by language and falls back if unavailable.';

  @override
  String settingsAsrLocalChannelsLine(String channels) {
    return 'Channels: $channels';
  }

  @override
  String get settingsAsrLocalOfflineModelLabel => 'Offline file model';

  @override
  String get settingsAsrLocalOfflineModelFollow => 'Follow active model';

  @override
  String get settingsAsrLocalOfflineModelHelp =>
      'Used for saved recordings; active live recordings stay on the primary model.';

  @override
  String settingsAsrLocalOfflineModelSaved(String name) {
    return 'Offline file model updated: $name';
  }

  @override
  String settingsAsrLocalDownloadSourceSaved(String source) {
    return 'Download source updated: $source';
  }

  @override
  String get detailEmptyTranscribe => 'Transcribe recording';

  @override
  String detailOfflineModelHintLocal(String name) {
    return 'Offline model: $name';
  }

  @override
  String get libraryDownloadAndTranscribe => 'Download & transcribe';

  @override
  String get libraryTranscribeSelected => 'Transcribe selected';

  @override
  String get libraryBatchTranscribePreparing =>
      'Preparing batch transcription…';

  @override
  String get libraryBatchTranscribeStopping => 'Stopping batch transcription…';

  @override
  String get libraryBatchTranscribeStoppingCurrentItem =>
      'Stopping… (cancelling current item)';

  @override
  String get libraryBatchTranscribeDialogTitle => 'Batch transcribe';

  @override
  String libraryBatchTranscribeDialogBodyMixed(
    int total,
    int existing,
    int missing,
  ) {
    return 'Of $total selected recordings, $existing already have transcripts and $missing do not.';
  }

  @override
  String libraryBatchTranscribeDialogBodyAllExisting(int total) {
    return 'All $total selected recordings already have transcripts. Re-transcribing will replace them.';
  }

  @override
  String libraryBatchTranscribeMissingOnly(int count) {
    return 'Untranscribed only ($count)';
  }

  @override
  String libraryBatchTranscribeOverwriteAll(int count) {
    return 'Re-transcribe all ($count)';
  }

  @override
  String libraryBatchTranscribeStoppedSummary(int transcribed) {
    return 'Batch transcription stopped. Transcribed: $transcribed';
  }

  @override
  String libraryBatchTranscribeStoppedWithFailure(
    int transcribed,
    int failed,
    String reason,
  ) {
    return 'Batch transcription stopped. Transcribed: $transcribed; failed: $failed ($reason)';
  }

  @override
  String libraryBatchTranscribedCount(int transcribed) {
    return 'Transcribed: $transcribed';
  }

  @override
  String libraryBatchTranscribedSkipped(int transcribed, int skipped) {
    return 'Transcribed: $transcribed; skipped existing: $skipped';
  }

  @override
  String libraryBatchTranscribedPending(int transcribed, int pending) {
    return 'Transcribed: $transcribed; unfinished: $pending';
  }

  @override
  String libraryBatchTranscribedSkippedPending(
    int transcribed,
    int skipped,
    int pending,
  ) {
    return 'Transcribed: $transcribed; skipped: $skipped; unfinished: $pending';
  }

  @override
  String libraryBatchTranscribedUnpersisted(int count) {
    return '$count failed to save locally';
  }

  @override
  String libraryBatchTranscribedPartialNotice(String notice) {
    return 'Note: $notice';
  }

  @override
  String libraryBatchTranscribedSummaryJoin(String first, String second) {
    return '$first; $second';
  }

  @override
  String get settingsAsrRecheckService => 'Recheck service';

  @override
  String get settingsAsrLocalDownloadFirstTooltip =>
      'Download this model before setting it as active';

  @override
  String settingsAsrLocalActiveModelMissing(String name) {
    return 'The selected model $name is not downloaded yet. Download it or pick a ready model.';
  }

  @override
  String settingsAsrLocalDownloadModelAction(String name, String size) {
    return 'Download $name ($size)';
  }

  @override
  String settingsAsrLocalOfflineModelMissingOption(String name) {
    return '$name (not downloaded)';
  }

  @override
  String settingsAsrLocalOfflineModelMissingNotice(String name) {
    return 'Offline model $name is not downloaded, so offline transcription cannot use it. Download it or reset to follow the active model.';
  }

  @override
  String get settingsAsrLocalOfflineModelResetFollow => 'Reset to active model';

  @override
  String get hotwordsCorruptBanner =>
      'The hotword dictionary file is damaged or unreadable (a backup was attempted). Automatic overwriting is paused.';

  @override
  String get hotwordsCorruptResetAction => 'Reset & overwrite';

  @override
  String get hotwordsCorruptResetDone => 'Hotword dictionary file reset';

  @override
  String get hotwordsCorruptConfirmTitle => 'Overwrite damaged hotwords file?';

  @override
  String get hotwordsCorruptConfirmBody =>
      'The existing hotword dictionary file could not be read (a backup was attempted). Saving now will overwrite it with the current list.';

  @override
  String get hotwordsCorruptConfirmAction => 'Overwrite';

  @override
  String get hotwordsRetryLoadAction => 'Retry loading';

  @override
  String get hotwordsLoadFailedState =>
      'The hotword dictionary is not loaded, so existing hotwords are unavailable. Retry loading, or reset it and add hotwords again.';

  @override
  String get hotwordsReloadedAfterConflict =>
      'The hotword dictionary was updated elsewhere and has been reloaded. Review it, then repeat your change.';

  @override
  String get libraryAsrDestinationChangedTitle =>
      'Transcription service changed';

  @override
  String get libraryAsrDestinationSettingsChangedTitle =>
      'Transcription settings changed';

  @override
  String libraryAsrDestinationChangedBody(
    String oldDestination,
    String newDestination,
    int count,
  ) {
    return 'Paused. Previous service: $oldDestination; new service: $newDestination. Continuing sends the remaining $count recordings to the new service.';
  }

  @override
  String libraryAsrDestinationSettingsChangedBody(
    String destination,
    String changed,
    int count,
  ) {
    return 'Paused. The transcription settings for $destination changed ($changed). Continuing sends the remaining $count recordings to the new settings.';
  }

  @override
  String libraryAsrDestinationChangeJoin(String first, String second) {
    return '$first, $second';
  }

  @override
  String get libraryAsrDestinationChangeModel => 'model';

  @override
  String get libraryAsrDestinationChangeMode => 'mode';

  @override
  String get libraryAsrDestinationChangeCredentials => 'credentials';

  @override
  String get libraryAsrDestinationChangeSettings => 'connection settings';

  @override
  String get libraryAsrDestinationContinue => 'Continue on new service';

  @override
  String get libraryAsrDestinationCancelRemaining => 'Cancel remaining';

  @override
  String get libraryAsrDestinationOff => 'Transcription off';

  @override
  String get libraryAsrDestinationUnavailable =>
      'Current configuration unavailable';

  @override
  String get libraryAsrDestinationLocalHost => 'This Mac';

  @override
  String get libraryAsrDestinationDefaultHost => 'Provider default';

  @override
  String libraryAsrDestinationWithHost(String label, String host) {
    return '$label ($host)';
  }

  @override
  String detailTranscribePausedDestination(
    String oldDestination,
    String newDestination,
  ) {
    return 'Transcription paused. Previous service: $oldDestination; new service: $newDestination. Start transcription again to continue.';
  }

  @override
  String detailTranscribePausedSettingsChanged(
    String destination,
    String changed,
  ) {
    return 'Transcription paused. The transcription settings for $destination changed ($changed). Start transcription again to continue.';
  }

  @override
  String get settingsAsrErrorLocalEngineNotReady =>
      'The local transcription engine was not ready in time.';

  @override
  String get detailLiveTranscriptionIssueHint =>
      'Live transcription did not finish. The recording is saved; you can transcribe it again from this page.';

  @override
  String get settingsAsrLocalTruncatedNotice =>
      'The local engine output reached its length limit; the transcript may be incomplete.';

  @override
  String get detailTranscriptPartialNotice =>
      'This transcript is a partial result and may be incomplete; you can transcribe it again.';

  @override
  String get asrLocalKeptExistingTranscript =>
      'The new transcription was incomplete, so the existing complete transcript was kept.';

  @override
  String libraryBatchTranscribedKeptExisting(int count) {
    return 'Kept existing complete transcripts: $count';
  }

  @override
  String get wifiSheetPreparingHotspot => 'Preparing the device hotspot…';

  @override
  String get wifiSheetTitleVerifying => 'Checking local recordings…';

  @override
  String get wifiSheetVerifyingDetail =>
      'Checking the files saved on this Mac.';

  @override
  String get wifiResultTitleSaved => 'Recordings saved';

  @override
  String get wifiResultTitlePartial => 'Some recordings saved';

  @override
  String get wifiResultTitleNotConfirmed => 'Export not confirmed';

  @override
  String wifiResultSummarySaved(int count) {
    return 'Complete files saved: $count.';
  }

  @override
  String wifiResultSummaryPartial(int saved, int failed) {
    return 'Files saved: $saved. Not saved: $failed.';
  }

  @override
  String wifiResultSummaryNotConfirmed(int count) {
    return 'Unconfirmed save results: $count.';
  }

  @override
  String wifiResultSummaryMixed(int count) {
    return 'Could not verify the save result for $count files.';
  }

  @override
  String get wifiResultSummaryNoneSaved =>
      'No files were saved in this export.';

  @override
  String wifiResultReasonIntegrityFailed(int count) {
    return 'Integrity check failed: $count.';
  }

  @override
  String wifiResultReasonWavConversionFailed(int count) {
    return 'WAV copy failed: $count. The originals were saved.';
  }

  @override
  String wifiResultReasonOwnershipUnconfirmed(int count) {
    return 'Ownership unconfirmed: $count.';
  }

  @override
  String wifiResultReasonMissingOrUnusable(int count) {
    return 'Not saved locally: $count.';
  }

  @override
  String get wifiResultNextStepRetry =>
      'You can export the unsaved files again.';

  @override
  String get wifiResultNextStepCheckLibrary =>
      'Check your local library before exporting again.';

  @override
  String get wifiResultNextStepOriginalsKept =>
      'The originals are saved and can be used as usual.';

  @override
  String wifiResultDetailsToggle(int count) {
    return 'View details ($count)';
  }

  @override
  String get wifiResultDetailsColumnFile => 'File name';

  @override
  String get wifiResultDetailsColumnStatus => 'Status';

  @override
  String get wifiResultStatusIntegrityFailed => 'Integrity failed';

  @override
  String get wifiResultStatusWavConversionFailed => 'WAV copy failed';

  @override
  String get wifiResultStatusOwnershipUnconfirmed => 'Ownership unconfirmed';

  @override
  String get wifiResultStatusMissingOrUnusable => 'Not saved locally';

  @override
  String get wifiResultCopyDiagnostics => 'Copy diagnostics';

  @override
  String get wifiResultDiagnosticsCopied => 'Diagnostics copied';

  @override
  String get wifiResultViewLocal => 'View local recordings';

  @override
  String get wifiSheetRetryExport => 'Try export again';

  @override
  String get errorExportOwnershipUnconfirmed =>
      'Could not confirm who owns the exported files. Check your local library first.';

  @override
  String get errorExportMissingOrUnusable =>
      'Files could not be saved locally. Export again.';

  @override
  String get batchTaskDeviceDeletePreparing =>
      'Preparing to delete device recordings…';

  @override
  String get batchTaskDeviceDeleteRunning => 'Deleting device recordings';

  @override
  String get batchTaskDeviceDeleteVerifying =>
      'Verifying the device recording list…';

  @override
  String batchTaskItemSemantics(int index, int total) {
    return 'Processing item $index of $total';
  }

  @override
  String batchTaskDeviceDeleteSucceeded(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Deleted $count device recordings',
      one: 'Deleted 1 device recording',
    );
    return '$_temp0';
  }

  @override
  String batchTaskDeviceDeletePartial(int deleted, int unconfirmed) {
    return 'Deleted $deleted; $unconfirmed not yet confirmed';
  }

  @override
  String get batchTaskDeviceDeletePartialHint => 'Unconfirmed recordings kept';

  @override
  String get batchTaskDeviceDeleteFailed => 'Couldn’t delete device recordings';

  @override
  String get batchTaskDeviceDeleteFailedLink =>
      'Device not connected or the link dropped; the result is unknown';

  @override
  String get batchTaskDeviceDeleteFailedLocked =>
      'A recording is still saving or its state is unknown. Try again later.';

  @override
  String get batchTaskDeviceDeleteFailedUnconfirmed =>
      'The device did not confirm the deletion; the recordings are still on it';

  @override
  String get batchTaskDeviceDeleteFailedBusy =>
      'The device is busy; nothing was deleted. Try again later.';

  @override
  String get batchTaskLocalDeletePreparing =>
      'Preparing to delete local recordings…';

  @override
  String get batchTaskLocalDeleteRunning => 'Deleting local recordings';

  @override
  String batchTaskLocalDeleteFailed(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Couldn’t delete $count recordings',
      one: 'Couldn’t delete 1 recording',
    );
    return '$_temp0';
  }

  @override
  String batchTaskDownloadingLabel(String label) {
    return 'Downloading… $label';
  }

  @override
  String batchTaskTranscribingLabel(String label) {
    return 'Transcribing… $label';
  }

  @override
  String get libraryExitSelection => 'Exit selection';

  @override
  String get libraryExitSelectionTaskContinues =>
      'Exit selection; the task will continue';

  @override
  String get libraryStorageUpdating => 'updating…';

  @override
  String get detailCopySegment => 'Copy this segment';

  @override
  String get detailCopied => 'Copied';

  @override
  String get detailCopyFailed => 'Copy failed. Try again.';

  @override
  String detailCopySegmentSemantics(int index, String time) {
    return 'Copy segment $index, time $time';
  }
}
