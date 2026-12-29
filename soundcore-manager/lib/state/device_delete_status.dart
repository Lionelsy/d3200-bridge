/// Read-only projection of the controller's device-side delete decision.
///
/// Pure Dart (no Flutter, no `dart:io`, no BLE): the controller stores at most
/// one [DeviceDeleteStatus] per device file id and the UI only formats it.
/// Nothing in this file is an input to the delete policy — it records a
/// decision that was already made, so changing it can never change what is
/// deleted or kept.
library;

/// Where a device file's delete intent stands.
enum DeviceDeleteStage {
  /// An intent exists and is still waiting: a hold, a retry, or a delete whose
  /// outcome the device has not confirmed yet.
  pending,

  /// A fresh device inventory proved the file is gone.
  deleted,

  /// The decision resolved by keeping the device file.
  kept,

  /// A delete was attempted but its outcome cannot be proven either way.
  unknown,
}

/// Why the controller reached a [DeviceDeleteStage].
///
/// Every value has a real write point in `RecorderController`; values the
/// controller never produces are deliberately absent.
enum DeviceDeleteReason {
  /// The confirmation inventory proved the deletion.
  confirmed,

  /// The device inventory has not listed the file yet (short retry).
  manifestPending,

  /// The device file changed after the App's final, so a finalize-tail claim
  /// can never be applied to it.
  manifestStale,

  /// The device is recording, or its realtime stream is still active.
  deviceBusy,

  /// A delete write went out; the confirmation inventory has not answered.
  awaitingConfirmation,

  /// The local copy is not provably byte-complete, so the device copy is kept.
  localIncomplete,

  /// The take was paused at least once; it is no longer one uninterrupted App
  /// take.
  pausedTake,

  /// The link dropped before the App asked to stop; the take boundary is
  /// unknown.
  interruptedTake,

  /// The App neither started nor stopped this take (device key or another
  /// host).
  deviceKeyTake,

  /// The local copy is complete but the device manifest holds a different
  /// number of bytes.
  manifestMismatch,

  /// The device explicitly refused the delete command.
  ackRejected,

  /// The confirmation inventory still lists the file.
  stillPresent,

  /// A new take started before the unwritten intent could be resolved.
  supersededByNewTake,

  /// The device reported this file id for a new take (id reused or still in
  /// use), so the old intent must not delete it.
  fileIdReused,

  /// “Delete when done” was off when the decision ran.
  autoDeleteDisabled,

  /// The confirmation inventory timed out or could not prove anything.
  listTimeout,

  /// The link was gone before the decision could be completed.
  disconnected,
}

/// Immutable, presentation-safe snapshot of one file's delete decision.
///
/// Contains no paths, file names, device ids or raw error text: only the
/// decision stage, its reason, and the policy's local-completeness verdict.
class DeviceDeleteStatus {
  const DeviceDeleteStatus({
    required this.stage,
    required this.reason,
    required this.localCopyConfirmed,
  });

  final DeviceDeleteStage stage;
  final DeviceDeleteReason reason;

  /// The delete policy proved the Mac-local copy byte-complete for the take
  /// (`bytesReceived > 0`, no sequence gaps, not resumed, not integrity
  /// suspect, `.opus` length == `bytesReceived`) and, when the provenance
  /// index holds a record for that exact path, owned by the current recorder.
  /// Never derived from the loose “file exists and is non-empty” export check.
  final bool localCopyConfirmed;

  @override
  bool operator ==(Object other) =>
      other is DeviceDeleteStatus &&
      other.stage == stage &&
      other.reason == reason &&
      other.localCopyConfirmed == localCopyConfirmed;

  @override
  int get hashCode => Object.hash(stage, reason, localCopyConfirmed);

  @override
  String toString() =>
      'DeviceDeleteStatus(${stage.name}, ${reason.name}, '
      'localCopyConfirmed: $localCopyConfirmed)';
}
