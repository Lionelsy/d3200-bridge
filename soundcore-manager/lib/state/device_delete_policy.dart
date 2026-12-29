/// Guardrails for deleting a device-side recording after an App-owned
/// microphone session.
///
/// This module is deliberately pure Dart (no Flutter, no `dart:io`, no BLE): it
/// only turns a snapshot of already-verified facts into one of three decisions,
/// so the risky part can be unit-tested without a device. The rules mirror the
/// frozen R1a invariants (I1–I8):
///
/// * only a take the App started *and* stopped may ever be deleted;
/// * the local copy must be provably complete before deleting;
/// * anything unconfirmed is held or dropped, never guessed.
enum DeleteDecision {
  /// Every guard passed: the caller may send exactly one delete command for
  /// this file and then forget the candidate.
  delete,

  /// Not enough information yet (device is busy, or the device file manifest
  /// entry has not arrived). Keep the candidate and retry later; never delete
  /// now.
  hold,

  /// A hard condition failed. Forget the candidate and keep the device file.
  drop,
}

/// Immutable facts gathered immediately before a delete decision.
///
/// A caller builds this from its own state right before deciding, so `hold`
/// and the pre-delete re-check both see fresh values.
class DeviceDeleteFacts {
  const DeviceDeleteFacts({
    required this.autoDeleteEnabled,
    required this.hasAppTake,
    required this.appStopRequested,
    required this.takePaused,
    required this.takeInterrupted,
    required this.takeFileId,
    required this.finalFileId,
    required this.bytesReceived,
    required this.sequenceGaps,
    required this.resumedSession,
    required this.integritySuspect,
    required this.opusExists,
    required this.opusLength,
    required this.devicePayloadBytes,
    required this.currentlyRecording,
    required this.realtimeActive,
    this.fileIdWasPreExisting = false,
    this.identityUnproven = false,
    this.localCopyOwned = true,
  });

  /// User setting “delete device recording when done”. When false nothing is
  /// ever deleted.
  final bool autoDeleteEnabled;

  /// An App take token exists for this session (App `startRecord()` ran).
  final bool hasAppTake;

  /// The App itself requested the stop (`stopRecord()`), not a device key.
  final bool appStopRequested;

  /// The take was paused at least once; the device file is no longer one
  /// uninterrupted App take.
  final bool takePaused;

  /// The connection dropped before the App stop; the take boundary is unknown.
  final bool takeInterrupted;

  /// fileId bound to the App take at realtime final.
  final int? takeFileId;

  /// fileId reported by the realtime final event.
  final int? finalFileId;

  /// Bytes of decoded audio the realtime stream claimed to write.
  final int bytesReceived;

  /// Number of missing/duplicated slice sequence numbers seen in the stream.
  final int sequenceGaps;

  /// True when the session appended to an existing device file.
  final bool resumedSession;

  /// True when the realtime stream could not prove the local bytes form one
  /// contiguous take (takeover-started session, pre-head slice, conflicting
  /// duplicate, …). Such a copy is never proof that the device file is safely
  /// mirrored, even when its length happens to match.
  final bool integritySuspect;

  /// Whether the local `.opus` copy exists.
  final bool opusExists;

  /// Size of the local `.opus` copy in bytes.
  final int opusLength;

  /// The device file manifest `payloadBytes` for the same fileId.
  ///
  /// `null` means the manifest entry has not arrived yet (retry later).
  final int? devicePayloadBytes;

  /// The device is currently recording (`recording || recordingPaused`).
  final bool currentlyRecording;

  /// The realtime stream is currently active.
  final bool realtimeActive;

  /// The device file id already existed before the App start (post-start
  /// `1A06` named a pre-start id). The id may have been reused: the device
  /// file is never this take's own recording.
  final bool fileIdWasPreExisting;

  /// The take identity could not be proven (missing/damaged journal, device
  /// clock mismatch, cross-process ambiguity). Such a mirror is never delete
  /// proof, even when every byte check passes.
  final bool identityUnproven;

  /// Whether the provenance index allows the local copy to authorize a delete
  /// for the current recorder. When the index has a record for the copy's
  /// exact path, that record must belong to the current recorder (a null
  /// owner matches only while no recorder is known at all) and still match
  /// the disk facts; a path without a record keeps the existing behaviour and
  /// reports true.
  final bool localCopyOwned;
}

/// Stateless decision function; one instance can be shared.
class DeviceDeletePolicy {
  const DeviceDeletePolicy();

  /// Maps a fresh facts snapshot to delete / hold / drop.
  ///
  /// Order matters: ownership gates first, then local completeness, then
  /// “busy” holds, and only then the device manifest byte check.
  DeleteDecision decide(DeviceDeleteFacts f) {
    // Ownership: only an App-started, App-stopped, uninterrupted take.
    if (!f.autoDeleteEnabled ||
        !f.hasAppTake ||
        !f.appStopRequested ||
        f.takePaused ||
        f.takeInterrupted ||
        f.fileIdWasPreExisting ||
        f.identityUnproven) {
      return DeleteDecision.drop;
    }
    final takeFileId = f.takeFileId;
    final finalFileId = f.finalFileId;
    // The spec only binds `id > 0` (§2.3); rejecting non-positive ids here too
    // keeps a malformed 0/0 pair from ever reaching `delete`.
    if (takeFileId == null ||
        finalFileId == null ||
        takeFileId <= 0 ||
        finalFileId <= 0 ||
        takeFileId != finalFileId) {
      return DeleteDecision.drop;
    }
    // Local copy must be provably complete.
    if (f.bytesReceived <= 0 ||
        f.sequenceGaps > 0 ||
        f.resumedSession ||
        f.integritySuspect ||
        !f.opusExists ||
        f.opusLength != f.bytesReceived ||
        !f.localCopyOwned) {
      return DeleteDecision.drop;
    }
    // The device is still using the file; decide once it is idle.
    if (f.currentlyRecording || f.realtimeActive) {
      return DeleteDecision.hold;
    }
    // Manifest entry not fetched yet: short retry, never a blind delete.
    final manifestBytes = f.devicePayloadBytes;
    if (manifestBytes == null) {
      return DeleteDecision.hold;
    }
    // The device holds a different amount of audio than the local copy.
    if (manifestBytes != f.opusLength) {
      return DeleteDecision.drop;
    }
    return DeleteDecision.delete;
  }

  /// Whether a dropped candidate can become deletable after one full offline
  /// pull of the same device file.
  ///
  /// The D3200 finalizes a file with a short tail that is never part of the
  /// realtime stream, so the live mirror is always shorter than the manifest.
  /// The tail length varies across runs (observed samples: 12–53 Opus frames /
  /// 1,920–8,480 B); this logic only requires `manifestBytes > opusLength`.
  /// That is not a reason to trust the device copy less; it is a reason to
  /// fetch the exact file over the offline pull path before deleting. Every
  /// other ownership/integrity gate still has to pass, and the local mirror
  /// itself must be byte-exact for what the live stream did deliver. A local
  /// copy *longer* than the manifest is corruption, not a finalize tail: this
  /// path never creates a completion claim for it. (A normal auto-transfer pass
  /// may still re-download such a file as an ordinary missing export, but the
  /// controller drops the delete claim first, so the device file is kept.)
  bool needsOfflineCompletion(DeviceDeleteFacts f) {
    if (!f.autoDeleteEnabled ||
        !f.hasAppTake ||
        !f.appStopRequested ||
        f.takePaused ||
        f.takeInterrupted ||
        f.fileIdWasPreExisting ||
        f.identityUnproven) {
      return false;
    }
    final takeFileId = f.takeFileId;
    final finalFileId = f.finalFileId;
    if (takeFileId == null ||
        finalFileId == null ||
        takeFileId <= 0 ||
        finalFileId <= 0 ||
        takeFileId != finalFileId) {
      return false;
    }
    if (f.bytesReceived <= 0 ||
        f.sequenceGaps > 0 ||
        f.resumedSession ||
        f.integritySuspect ||
        !f.opusExists ||
        f.opusLength != f.bytesReceived ||
        f.opusLength <= 0 ||
        !f.localCopyOwned) {
      return false;
    }
    final manifestBytes = f.devicePayloadBytes;
    if (manifestBytes == null || manifestBytes <= 0) return false;
    return manifestBytes > f.opusLength;
  }

  /// Whether the caller should keep this candidate in its pending map.
  ///
  /// `hold` stays enqueued for retry; `drop` must not be kept.
  bool shouldEnqueue(DeviceDeleteFacts f) => decide(f) != DeleteDecision.drop;

  /// Whether the caller may send the delete command now.
  bool canDelete(DeviceDeleteFacts f) => decide(f) == DeleteDecision.delete;
}
