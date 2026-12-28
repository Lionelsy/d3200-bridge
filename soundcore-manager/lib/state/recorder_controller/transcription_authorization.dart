// Destination authorization for offline transcription tasks.
//
// Part of the recorder controller library; see
// `lib/state/recorder_controller.dart`.
part of '../recorder_controller.dart';

/// Destination identity one offline transcription task is authorized to use,
/// snapshotted when the task starts.
///
/// [armed] flips to true once ASR was observed enabled during the task, so a
/// task that started with ASR off pauses only when ASR was turned on and then
/// off again.
class _TranscriptionAuthorization {
  _TranscriptionAuthorization({
    required this.destination,
    required this.armed,
  });

  /// Destination authorized at task start; null when none was available.
  final TranscriptionDestination? destination;

  /// True when ASR was enabled at start or observed enabled during the task.
  bool armed;
}

/// One observed divergence from the authorized destination.
class _TranscriptionLoss {
  const _TranscriptionLoss({required this.off, required this.next});

  /// True when the loss is "transcription was turned off".
  final bool off;

  /// Destination active after the change; null when off or unavailable.
  final TranscriptionDestination? next;
}

extension _RecorderControllerTranscriptionAuthorization on RecorderController {
  /// Loads profiles on demand when the service runs profile mode.
  ///
  /// Local transcription must lock its destination even when the settings
  /// page has not loaded the profile document yet. Never throws: a failed load
  /// leaves the destination null and the existing unavailable path handles it.
  Future<void> _ensureTranscriptionProfilesLoaded() async {
    if (_asr.profilesEnabled && !_asr.profilesLoaded) {
      try {
        await _asr.loadProfiles(publishHealth: false);
      } catch (_) {}
    }
  }

  /// Snapshots the destination and arm state a task is authorized to use.
  ///
  /// Profile mode always returns a record (the destination may be null so a
  /// destination appearing later is detected). Legacy mode returns null when
  /// no destination can be derived, which keeps the baseline unavailable path
  /// without a lock.
  _TranscriptionAuthorization? _transcriptionAuthorization() {
    final destination = _asr.localTranscriptionDestination;
    final armed = asrEnabled;
    if (_asr.profilesEnabled || destination != null) {
      return _TranscriptionAuthorization(
        destination: destination,
        armed: armed,
      );
    }
    return null;
  }

  /// Compares the current configuration with [auth]; null when unchanged.
  ///
  /// Records that ASR was observed enabled, so turning ASR off after it was
  /// enabled pauses even when ASR was off at task start.
  _TranscriptionLoss? _transcriptionLoss(_TranscriptionAuthorization? auth) {
    if (auth == null) return null;
    if (asrEnabled) auth.armed = true;
    if (auth.armed && !asrEnabled) {
      return const _TranscriptionLoss(off: true, next: null);
    }
    final current = _asr.localTranscriptionDestination;
    if (current != auth.destination) {
      // Deleting the active profile or selecting Off clears the configured
      // destination inside the service before the controller finishes
      // stopping the engine and records asrEnabled = false. An armed task
      // that observes its active profile cleared is a destination-off loss,
      // even while asrEnabled still reads true, so approval cannot re-run the
      // remaining items against a missing destination. Unarmed deletes and
      // destinations that are null for another reason stay unavailable.
      final profileCleared = auth.armed &&
          current == null &&
          _asr.profilesEnabled &&
          _asr.profilesLoaded &&
          !_asr.profilesUnsupportedSchema &&
          !_asr.profilesCorrupt &&
          _asr.activeProfile == null;
      return _TranscriptionLoss(off: profileCleared, next: current);
    }
    return null;
  }

  /// Renders the user-facing pause message for [loss].
  ///
  /// The settings-changed variant applies when the previous and new
  /// destinations render identically (same profile label and host) but an
  /// identity field differs.
  String _transcriptionPauseMessage(
    AppLocalizations l,
    TranscriptionDestination? previous,
    _TranscriptionLoss loss,
  ) {
    final previousDescription = describeTranscriptionDestination(
      l,
      previous,
      off: false,
    );
    if (loss.off) {
      return l.detailTranscribePausedDestination(
        previousDescription,
        describeTranscriptionDestination(l, null, off: true),
      );
    }
    final next = loss.next;
    if (previous != null &&
        next != null &&
        previousDescription ==
            describeTranscriptionDestination(l, next, off: false)) {
      return l.detailTranscribePausedSettingsChanged(
        previousDescription,
        describeTranscriptionDestinationChange(l, previous, next),
      );
    }
    return l.detailTranscribePausedDestination(
      previousDescription,
      describeTranscriptionDestination(l, next, off: false),
    );
  }

  /// Paused outcome for one item when its task lost its authorized
  /// destination; [remainingPaths] lists the items still to transcribe.
  LocalTranscriptionOutcome _pausedLocalTranscriptionOutcome({
    required _TranscriptionAuthorization? auth,
    required _TranscriptionLoss loss,
    required List<String> remainingPaths,
  }) {
    final previous = auth?.destination;
    return LocalTranscriptionOutcome(
      status: LocalTranscriptionStatus.destinationChanged,
      message: _transcriptionPauseMessage(AppL10n.current, previous, loss),
      destinationChanged: true,
      destinationOff: loss.off,
      previousDestination: previous,
      newDestination: loss.next,
      remainingPaths: remainingPaths,
    );
  }

  /// Paused batch outcome derived from [pending] for the approval path.
  ///
  /// Keeps the pending record's remaining paths and destination fields; the
  /// prompt copy is chosen by the same selector rules as
  /// [_transcriptionPauseMessage].
  BatchTranscriptionOutcome _pausedBatchOutcomeFromPending(
    PendingTranscriptionApproval pending,
  ) {
    return BatchTranscriptionOutcome(
      transcribed: 0,
      skipped: 0,
      failed: const <BatchTranscriptionFailure>[],
      remainingPaths: pending.remainingPaths,
      cancelled: false,
      destinationChanged: true,
      destinationOff: pending.destinationOff,
      previousDestination: pending.previousDestination,
      newDestination: pending.newDestination,
    );
  }
}
