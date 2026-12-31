import '../l10n/app_l10n.dart';
import '../state/device_delete_status.dart';
import '../state/recorder_controller.dart';

export '../state/recording.dart' show RecordingTakeState;

/// Shared, side-effect-free presentation rules for a recording take.
///
/// The controller owns the facts ([RecordingViewData] plus
/// `deviceTakeMayBeOpen`); pages only choose where to render this derived
/// state. Keeping the priority and copy here prevents the activity bar, the
/// detail page and the file rows from drifting apart.

/// Resolve the one take state a page should render.
///
/// Priority: live > paused > unknown > finalizing > none. [unknown] is the
/// controller's owner-scoped "this device may still hold an App take" flag; it
/// only applies when the view is not already visibly live or paused.
RecordingTakeState recordingTakeState(
  RecordingViewData? view, {
  bool unknown = false,
}) {
  if (view == null) {
    return unknown ? RecordingTakeState.unknown : RecordingTakeState.none;
  }
  final state = view.takeState;
  if (state == RecordingTakeState.live || state == RecordingTakeState.paused) {
    return state;
  }
  if (unknown) return RecordingTakeState.unknown;
  return state;
}

/// Short label for a status row / pill.
String recordingTakeLabel(
  RecordingTakeState state, {
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  return switch (state) {
    RecordingTakeState.live => l.statusRecording,
    RecordingTakeState.paused => l.commonPaused,
    RecordingTakeState.unknown => l.menuStateTakeUnknown,
    RecordingTakeState.finalizing => l.commonSaving,
    RecordingTakeState.none => '',
  };
}

/// Formats a recorded or elapsed duration as `mm:ss`, or `h:mm:ss` from one
/// hour on.
///
/// Negative values clamp to zero and sub-second remainders truncate, matching
/// the library row duration copy and the menu bar elapsed clock. The hour
/// component is not zero-padded.
String formatRecordedDuration(Duration duration) {
  final totalSeconds = duration.isNegative ? 0 : duration.inSeconds;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  String two(int value) => value.toString().padLeft(2, '0');
  return hours > 0
      ? '$hours:${two(minutes)}:${two(seconds)}'
      : '${two(minutes)}:${two(seconds)}';
}

/// Detail-page header: falls back to the transcript title while idle.
String recordingDetailHeaderLabel(
  RecordingTakeState state, {
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  return state == RecordingTakeState.none
      ? l.recordingTranscriptTitle
      : recordingTakeLabel(state, l10n: l);
}

/// Detail-page bottom controls: the finalizing copy keeps the noun.
String recordingControlsLabel(
  RecordingTakeState state, {
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  return switch (state) {
    RecordingTakeState.live => l.statusRecording,
    RecordingTakeState.paused => l.commonPaused,
    RecordingTakeState.unknown => l.menuStateTakeUnknown,
    RecordingTakeState.finalizing => l.recordingSavingTake,
    RecordingTakeState.none => '',
  };
}

/// Activity bar entry label. The bar is still tappable while finalizing.
String activeRecordingBarLabel(
  RecordingTakeState state, {
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  return switch (state) {
    RecordingTakeState.live => l.recordingBarLiveOpen,
    RecordingTakeState.paused => l.recordingBarPausedOpen,
    RecordingTakeState.unknown => l.recordingBarUnknownOpen,
    RecordingTakeState.finalizing => l.recordingBarSavingOpen,
    RecordingTakeState.none => l.recordingBarOpen,
  };
}

/// Whether the shell should show the activity bar for [view].
///
/// Legacy views only set `live`/`paused`/`finalizing`/`audioLocked`; all of
/// those already surface through the derived state or the explicit
/// [RecordingViewData.audioLocked] check.
bool shouldShowActiveRecordingBar(
  RecordingViewData? view, {
  bool unknown = false,
}) {
  if (view == null) return false;
  return recordingTakeState(view, unknown: unknown) !=
          RecordingTakeState.none ||
      view.audioLocked;
}

/// File-row status suffix (`--:-- · <status>`), or null when there is none.
///
/// The take state stays dominant: a live/paused/finalizing row must not look
/// like a finished encrypted artifact. For an idle row, an undecrypted
/// `.opus.bin` gets an explicit warning before the transcript hint so the row
/// never promises playback it cannot deliver.
String? recordingRowStatus(
  RecordingViewData? view, {
  required bool hasTranscript,
  bool unknown = false,
  bool encryptedRaw = false,
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  final state = recordingTakeState(view, unknown: unknown);
  if (state != RecordingTakeState.none) {
    return recordingTakeLabel(state, l10n: l);
  }
  if (encryptedRaw) return l.recordingRowNotDecrypted;
  return hasTranscript ? l.recordingRowHasTranscript : null;
}

/// Detail-page line for the controller's device-delete decision.
///
/// Pure copy mapping for [DeviceDeleteStatus]. It never contains a path, a
/// file name, a MAC or raw error text, so it is safe on any surface. “本地副本
/// 已确认” is emitted only when the policy's local-completeness gate passed;
/// a missing status must not be rendered at all (see
/// [RecorderController.deviceDeleteStatusForFileId] — null means “no decision”,
/// never “confirmed”).
String deviceDeleteStatusLabel(
  DeviceDeleteStatus status, {
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  return switch (status.stage) {
    // A pending finalize-tail claim can still be short of the device manifest:
    // the realtime mirror has every received byte, but the tail has not been
    // pulled yet. Do not claim the full local copy is confirmed here.
    DeviceDeleteStage.pending => status.localCopyConfirmed
        ? l.recordingDeviceDeletePendingConfirmed
        : l.recordingDeviceDeletePending,
    DeviceDeleteStage.deleted => status.localCopyConfirmed
        ? l.recordingDeviceDeleteDeletedConfirmed
        : l.recordingDeviceDeleteDeleted,
    DeviceDeleteStage.unknown => l.recordingDeviceDeleteUnknown,
    DeviceDeleteStage.kept => switch (status.reason) {
      DeviceDeleteReason.localIncomplete =>
        l.recordingDeviceDeleteKeptLocalIncomplete,
      DeviceDeleteReason.manifestMismatch =>
        l.recordingDeviceDeleteKeptManifestMismatch,
      DeviceDeleteReason.manifestStale =>
        l.recordingDeviceDeleteKeptManifestStale,
      DeviceDeleteReason.pausedTake => l.recordingDeviceDeleteKeptPausedTake,
      DeviceDeleteReason.interruptedTake =>
        l.recordingDeviceDeleteKeptInterruptedTake,
      DeviceDeleteReason.deviceKeyTake =>
        l.recordingDeviceDeleteKeptDeviceKeyTake,
      DeviceDeleteReason.autoDeleteDisabled =>
        l.recordingDeviceDeleteKeptAutoDeleteDisabled,
      DeviceDeleteReason.ackRejected => l.recordingDeviceDeleteKeptAckRejected,
      DeviceDeleteReason.stillPresent => l.recordingDeviceDeleteKeptStillPresent,
      DeviceDeleteReason.supersededByNewTake =>
        l.recordingDeviceDeleteKeptSupersededByNewTake,
      DeviceDeleteReason.fileIdReused =>
        l.recordingDeviceDeleteKeptFileIdReused,
      _ => status.localCopyConfirmed
          ? l.recordingDeviceDeleteKeptLocalConfirmed
          : l.recordingDeviceDeleteKept,
    },
  };
}

/// Whether the detail page may offer a device download for [view].
///
/// Only an idle, local-path-less view is downloadable; live, paused, unknown
/// and finalizing takes are still owned by the device.
bool showsDeviceDownload(RecordingViewData view, {bool unknown = false}) =>
    recordingTakeState(view, unknown: unknown) == RecordingTakeState.none &&
    view.path == null &&
    !view.audioLocked;

/// Copy for an empty transcript area.
///
/// The download sentence is returned only when [showsDeviceDownload] is true,
/// i.e. when the page is actually rendering the download action. Callers that
/// render the download widget should pass [hasDeviceDownload] so a missing
/// path never promises an action that is not on screen.
String emptyRecordingHint(
  RecordingViewData view, {
  bool unknown = false,
  bool hasDeviceDownload = true,
  bool asrEnabled = false,
  bool localAsrEngine = false,
  bool localEngineStarting = false,
  AppLocalizations? l10n,
}) {
  final l = l10n ?? AppL10n.current;
  final state = recordingTakeState(view, unknown: unknown);
  if (state == RecordingTakeState.live) {
    if (asrEnabled) {
      if (localAsrEngine && localEngineStarting) {
        return l.recordingEmptyHintLiveLoadingModel;
      }
      return l.recordingEmptyHintLiveTranscribing;
    }
    return l.recordingEmptyHintLive;
  }
  if (state == RecordingTakeState.paused) {
    return l.recordingEmptyHintLive;
  }
  if (state == RecordingTakeState.finalizing) {
    return l.recordingEmptyHintFinalizing;
  }
  if (state == RecordingTakeState.unknown) {
    return l.recordingEmptyHintUnknown;
  }
  if (hasDeviceDownload && showsDeviceDownload(view, unknown: unknown)) {
    return l.recordingEmptyHintDownload;
  }
  return l.recordingEmptyHintNone;
}

/// Wide/medium workbench third-pane selection.
///
/// Priority: the active take (live/paused/unknown/finalizing), then the
/// explicit [selected] reference, then the newest local export. The pane never
/// silently switches to a device-only recording: a local selection whose file
/// disappeared falls back to the newest local recording or the empty state.
/// Only an explicit device-row choice (no path) keeps its device reference so
/// the pane can offer the download.
///
/// Both the shell (dock suppression) and Home (pane content) resolve through
/// this function so they cannot disagree about what the pane shows.
RecordingReference? resolveWorkbenchDetailReference(
  RecorderController controller, {
  RecordingReference? selected,
}) {
  final current = controller.currentRecordingReference;
  if (current != null) {
    final view = controller.recordingView(current);
    if (shouldShowActiveRecordingBar(
      view,
      unknown: controller.deviceTakeMayBeOpen,
    )) {
      return current;
    }
  }
  if (selected != null) {
    final resolved = _resolveWorkbenchReference(controller, selected);
    if (resolved != null) return resolved;
  }
  final first = controller.exportedPaths.firstOrNull;
  if (first == null) return null;
  return RecordingReference(
    fileId: controller.fileIdFromPath(first),
    path: first,
  );
}

RecordingReference? _resolveWorkbenchReference(
  RecorderController controller,
  RecordingReference reference,
) {
  final id =
      reference.fileId ??
      (reference.path == null
          ? null
          : controller.fileIdFromPath(reference.path!));
  if (id != null) {
    var path = controller.localPathFor(id);
    if (path == null) {
      for (final candidate in controller.exportedPaths) {
        if (controller.fileIdFromPath(candidate) == id) {
          path = candidate;
          break;
        }
      }
    }
    if (path != null) return RecordingReference(fileId: id, path: path);
    if (reference.path == null && reference.sessionId == null) {
      return controller.files.any((file) => file.fileId == id)
          ? RecordingReference(fileId: id)
          : null;
    }
    // A local selection whose path vanished falls back to the newest local.
    return null;
  }
  final path = reference.path;
  if (path != null && controller.exportedPaths.contains(path)) return reference;
  return reference.sessionId == null ? null : reference;
}

/// Why the App refuses to pause, resume or stop the active take, if it does.
String? takeReadOnlyReason(RecorderController c, AppLocalizations l) =>
    !c.activeTakeReadOnly
    ? null
    : (c.isDeviceButtonTake ? l.deviceTakeReadOnly : l.takeUnconfirmedReadOnly);

/// Title of the read-only take note shown in the live hero.
String takeReadOnlyTitle(RecorderController c, AppLocalizations l) =>
    c.isDeviceButtonTake ? l.detailDeviceTakeTitle : l.menuStateTakeUnknown;
