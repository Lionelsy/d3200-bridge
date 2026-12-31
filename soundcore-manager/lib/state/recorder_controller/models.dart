part of '../recorder_controller.dart';

enum AppPhase { idle, scanning, connecting, ready, busy }

/// Outcome of re-checking a kept or unknown device-delete decision.
enum DeviceDeleteRecheckOutcome { deleted, kept, unavailable }

/// Result of [RecorderController.recheckAndDeleteDeviceCopy].
class DeviceDeleteRecheckResult {
  const DeviceDeleteRecheckResult._(this.outcome, this.reason);

  const DeviceDeleteRecheckResult.deleted()
    : this._(DeviceDeleteRecheckOutcome.deleted, null);

  const DeviceDeleteRecheckResult.kept(DeviceDeleteReason reason)
    : this._(DeviceDeleteRecheckOutcome.kept, reason);

  const DeviceDeleteRecheckResult.unavailable()
    : this._(DeviceDeleteRecheckOutcome.unavailable, null);

  final DeviceDeleteRecheckOutcome outcome;
  final DeviceDeleteReason? reason;
}

/// What the current busy window is actually doing, for menu-bar wording only.
///
/// This is a *display* fact, never a capability: `canStart`/`canStop`, delete,
/// download and export gates must keep using their existing booleans. It can
/// be non-null in a window the menu does not treat as busy (for example a
/// delete lock that has not turned the phase busy yet), so callers must gate
/// on their own busy flag before showing any busy copy (`menu_bar_snapshot.dart`
/// does). The interruptible background auto transfer yields `null`.
enum BusyKind { connecting, exporting, downloading, deleting, syncing, saving }

/// Why a local batch rename item failed, independent of localized copy.
///
/// Callers that need to branch on the cause must read this kind instead of
/// comparing the human-readable [BatchRenameFailure.reason] text.
enum BatchRenameFailureKind { other, recordingInUse }

/// One failed item in a local batch rename. [reason] is user-readable and
/// specific (`同名文件已存在`, `文件名不合法`, ...), never a generic fallback.
class BatchRenameFailure {
  const BatchRenameFailure({
    required this.path,
    required this.label,
    required this.reason,
    this.kind = BatchRenameFailureKind.other,
  });

  /// The original path; failed items are never moved.
  final String path;
  final String label;
  final String reason;

  /// Structured failure category; defaults to [BatchRenameFailureKind.other].
  final BatchRenameFailureKind? kind;
}

/// Raised by [RecorderController.prepareLocalSharePaths] when a selected
/// recording cannot be materialized as a playable file.
///
/// Sharing is all-or-nothing: the caller receives nothing from the failed
/// batch, and every generated sidecar is removed before this is thrown.
class LocalSharePreparationException implements Exception {
  const LocalSharePreparationException(this.failed);

  /// One user-facing line per failed recording (name + reason).
  final List<String> failed;

  @override
  String toString() =>
      'LocalSharePreparationException(${failed.length} failed)';
}

/// Per-item result of [RecorderController.renameLocalExports].
class BatchRenameOutcome {
  const BatchRenameOutcome({
    required this.renamed,
    required this.unchanged,
    required this.failed,
    required this.newPaths,
  });

  final int renamed;

  /// Items whose target name equals their current name (label unchanged).
  final int unchanged;

  final List<BatchRenameFailure> failed;

  /// New paths of the items that were actually renamed, in input order.
  final List<String> newPaths;
}

/// One failed item in [RecorderController.downloadFilesOverBle].
///
/// [reason] is user-readable and specific (`连接中断`, `下载失败`,
/// `录音正在使用`), never a generic fallback.
typedef BatchDownloadFailure = ({int fileId, String reason});

/// Per-item result of [RecorderController.downloadFilesOverBle].
class BatchDownloadOutcome {
  const BatchDownloadOutcome({
    required this.downloaded,
    required this.skipped,
    required this.failed,
    required this.remainingIds,
    required this.cancelled,
  });

  /// Items this call pulled and registered as a local export.
  final int downloaded;

  /// Items that already had a complete local copy when the batch started.
  /// They are not failures and must not appear in [remainingIds].
  final int skipped;

  /// Items that failed, in input order.
  ///
  /// Includes the item at which the batch had to stop before its pull started
  /// (disconnect / live take): that item is the first one the user must retry,
  /// even though it was never attempted. Items after it are only listed in
  /// [remainingIds].
  final List<BatchDownloadFailure> failed;

  /// Items that are not complete yet: failed items plus the ones never
  /// attempted (cancelled, disconnected, live take). Retry only these.
  final List<int> remainingIds;

  /// True when [RecorderController.cancelBleBatchDownload] stopped the batch
  /// during its run; an item already on the wire completes and is counted.
  /// [failed] may still be non-empty: items that failed before the stop are
  /// kept there and in [remainingIds].
  final bool cancelled;
}

/// One failed item in [RecorderController.transcribeLocalExports].
typedef BatchTranscriptionFailure = ({String path, String reason});

/// Per-item result of [RecorderController.transcribeLocalExports].
class BatchTranscriptionOutcome {
  const BatchTranscriptionOutcome({
    required this.transcribed,
    required this.skipped,
    required this.failed,
    required this.remainingPaths,
    required this.cancelled,
    this.unpersisted = 0,
    this.partialNoticeCount = 0,
    this.firstNotice,
    this.keptExisting = 0,
    this.destinationChanged = false,
    this.destinationOff = false,
    this.previousDestination,
    this.newDestination,
  });

  /// Items this call transcribed and persisted cleanly.
  final int transcribed;

  /// Items skipped because a transcript already existed and
  /// `overwriteExisting` was false. Never included in [remainingPaths].
  final int skipped;

  /// Items that failed, in input order.
  final List<BatchTranscriptionFailure> failed;

  /// Items that are not complete yet: failed items plus items never attempted
  /// due to cancellation. Retry only these.
  final List<String> remainingPaths;

  /// True when [RecorderController.cancelBatchTranscription] stopped the batch
  /// during its run. Already-completed items stay persisted.
  final bool cancelled;

  /// Items transcribed in memory whose disk persistence failed
  /// (`LocalTranscriptionStatus.doneUnpersisted`).
  final int unpersisted;

  /// Completed items that carried a user-visible partial or fallback notice.
  final int partialNoticeCount;

  /// First user-visible partial/fallback notice text from completed items.
  final String? firstNotice;

  /// Items whose existing complete transcript was kept because the new result
  /// was partial. Counted separately from [transcribed] and never included in
  /// [remainingPaths].
  final int keptExisting;

  /// True when the batch paused because its authorized destination changed.
  final bool destinationChanged;

  /// True when the pause is because transcription was turned off.
  final bool destinationOff;

  /// Destination the batch was authorized to use; null when none was available
  /// at start.
  final TranscriptionDestination? previousDestination;

  /// Destination observed after the change; null when transcription is off or
  /// no destination is available.
  final TranscriptionDestination? newDestination;
}

/// A paused batch waiting for the user to approve its new destination or
/// cancel the remaining items.
///
/// In-memory only: cleared by dispose, cancel, approval and the start of any
/// new transcription task.
class PendingTranscriptionApproval {
  const PendingTranscriptionApproval({
    required this.remainingPaths,
    required this.overwriteExisting,
    required this.previousDestination,
    required this.newDestination,
    required this.destinationOff,
  });

  /// Items still to transcribe, in retry order (earlier failures included).
  final List<String> remainingPaths;

  /// Whether the approved retry overwrites existing transcripts.
  final bool overwriteExisting;

  /// The destination the paused batch was originally authorized to use; null
  /// when none was available at start.
  final TranscriptionDestination? previousDestination;

  /// The destination currently active; null when transcription is off or no
  /// destination is available.
  final TranscriptionDestination? newDestination;

  /// True when transcription is currently turned off.
  final bool destinationOff;
}

/// Which batch operation a [BatchProgress] describes.
enum BatchProgressKind { bleDownload, localTranscribe }

/// Lightweight, immutable progress snapshot for the selection toolbar.
///
/// The UI must read the current item index from here instead of guessing from
/// row spinners; [canCancel] says whether a cancel action is meaningful.
class BatchProgress {
  const BatchProgress({
    required this.kind,
    required this.index,
    required this.total,
    required this.label,
    required this.canCancel,
  });

  final BatchProgressKind kind;

  /// 1-based index of the item currently being processed.
  final int index;
  final int total;
  final String label;
  final bool canCancel;
}

/// Which batch operation a [BatchTaskSnapshot] describes.
enum BatchTaskKind { deviceDelete, localDelete, bleDownload, localTranscribe }

/// `preparing` and `verifying` are active phases; the three outcome phases are
/// terminal.
enum BatchTaskPhase {
  preparing,
  running,
  verifying,
  succeeded,
  partial,
  failed,
}

/// Controller-published batch task. Delete kinds publish only active phases;
/// download / transcribe publish `running` from [BatchProgress] and `preparing`
/// while their run flag is set before the first progress.
class BatchTaskSnapshot {
  const BatchTaskSnapshot({
    required this.kind,
    required this.phase,
    this.index = 0,
    this.total = 0,
    this.label,
    this.cancelRequested = false,
  });

  final BatchTaskKind kind;
  final BatchTaskPhase phase;

  /// 1-based item being processed while running; 0 otherwise.
  final int index;
  final int total;
  final String? label;
  final bool cancelRequested;

  bool get isActive =>
      phase == BatchTaskPhase.preparing ||
      phase == BatchTaskPhase.running ||
      phase == BatchTaskPhase.verifying;

  bool get isTerminal => !isActive;

  /// Only bleDownload and localTranscribe own an abort contract.
  bool get canCancel =>
      kind == BatchTaskKind.bleDownload ||
      kind == BatchTaskKind.localTranscribe;

  /// null = indeterminate. running: delete kinds `(index - 1) / total` (the
  /// in-flight item never counts as deleted); download / transcribe
  /// `index / total`; every other phase null. Clamped to 0..1.
  double? get fraction {
    if (phase != BatchTaskPhase.running || total <= 0) return null;
    final deleteKind =
        kind == BatchTaskKind.deviceDelete || kind == BatchTaskKind.localDelete;
    return (deleteKind ? (index - 1) / total : index / total)
        .clamp(0.0, 1.0)
        .toDouble();
  }

  /// Omitting [label] keeps the previous label.
  BatchTaskSnapshot copyWith({
    BatchTaskKind? kind,
    BatchTaskPhase? phase,
    int? index,
    int? total,
    String? label,
    bool? cancelRequested,
  }) => BatchTaskSnapshot(
    kind: kind ?? this.kind,
    phase: phase ?? this.phase,
    index: index ?? this.index,
    total: total ?? this.total,
    label: label ?? this.label,
    cancelRequested: cancelRequested ?? this.cancelRequested,
  );

  /// [BatchProgress] → `running` snapshot; null stays null.
  static BatchTaskSnapshot? fromProgress(BatchProgress? p) {
    if (p == null) return null;
    return BatchTaskSnapshot(
      kind: p.kind == BatchProgressKind.bleDownload
          ? BatchTaskKind.bleDownload
          : BatchTaskKind.localTranscribe,
      phase: BatchTaskPhase.running,
      index: p.index,
      total: p.total,
      label: p.label,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BatchTaskSnapshot &&
          other.kind == kind &&
          other.phase == phase &&
          other.index == index &&
          other.total == total &&
          other.label == label &&
          other.cancelRequested == cancelRequested;

  @override
  int get hashCode =>
      Object.hash(kind, phase, index, total, label, cancelRequested);
}

/// Immutable byte progress of the BLE pull that currently owns
/// [RecorderController.activeBleDownloadFileId].
///
/// [expected] is 0 until either the device list or the file head supplies a
/// size. The value is replaced (never mutated) on the existing 250 ms
/// notification throttle, so the UI can render bytes and percentage without
/// guessing from [BatchProgress].
class BleDownloadProgress {
  const BleDownloadProgress({
    required this.fileId,
    required this.received,
    required this.expected,
  });

  final int fileId;
  final int received;
  final int expected;

  /// 0…1, or null when the size is not known yet.
  double? get fraction =>
      expected > 0 ? (received / expected).clamp(0.0, 1.0) : null;
}

/// Complete `bound_device.json` payload captured when persistence is
/// requested. Written later, unchanged, by the serial device queue.
typedef _DeviceSnapshot = ({
  bool bound,
  ScannedDevice? device,
  DeviceInfoModel? info,
  String? infoDeviceId,
});

/// One in-flight `.opus → .wav` conversion for one source path.
///
/// [epoch] is the source file id's fresh-open generation when the conversion
/// started and [token] the take that owns the bytes (`null` for offline /
/// catalogue conversions). [identity], [sourceVersion] and [sourceBytes] are
/// the source recording's provenance captured before the first await; a caller
/// may share the conversion only when every one of them matches, and any other
/// caller waits for [settled], which the creator completes after its
/// post-check, quarantine and registration, so it never renames over an output
/// another writer is still publishing.
class _WavConversion {
  _WavConversion(
    this.future,
    this.epoch,
    this.token, {
    required this.identity,
    required this.sourceVersion,
    required this.sourceBytes,
  });

  final Future<String> future;
  final int epoch;
  final int? token;
  final int identity;
  final int sourceVersion;
  final int sourceBytes;
  final Completer<void> settled = Completer<void>();

  void settle() {
    if (!settled.isCompleted) settled.complete();
  }
}

/// One background catalogue conversion that failed for the exact bytes that
/// were on disk when it failed.
///
/// Keyed by the `.opus` path. A retry is skipped only while both the length
/// and the mtime are unchanged, so a rewritten file is always tried again.
class _FailedWavConversion {
  const _FailedWavConversion({
    required this.fileId,
    required this.length,
    required this.modified,
  });

  final int? fileId;
  final int length;
  final DateTime modified;
}

/// The `just_audio` streams [RecorderController] subscribes to.
///
/// Host tests have no real audio source, so an un-loaded `AudioPlayer` cannot
/// emit deterministic position/duration/state changes. A test can pass
/// `StreamController`s here and drive the controller through the exact
/// listeners [_wirePlayer] installs in production. Every field left null falls
/// back to the matching `AudioPlayer` stream.
class PlaybackStreams {
  const PlaybackStreams({
    this.playerState,
    this.position,
    this.duration,
    this.processingState,
  });

  final Stream<PlayerState>? playerState;
  final Stream<Duration>? position;
  final Stream<Duration?>? duration;
  final Stream<ProcessingState>? processingState;
}

/// One microphone take's navigation identity and finalize state.
///
/// Transcripts are historical/read-only, so a session no longer carries any
/// speech configuration or draft text.
class _RecordingSession {
  _RecordingSession(this.id);
  final String id;
  int? fileId;
  String? path;
  bool paused = false;
  bool finalizing = false;
}

/// Ownership token for one microphone take the App started itself.
///
/// `paused` / `interrupted` are one-way: once a take was paused or the link
/// dropped, its device file is never treated as one uninterrupted App take.
class _AppTake {
  _AppTake({
    required this.startedAt,
    required this.preStartIds,
    required this.token,
  });

  /// Local clock at App start (before the idle probe).
  final DateTime startedAt;

  /// Device file ids that already existed before the App sent start.
  final Set<int> preStartIds;

  /// Identity of this take for the realtime stream and delete attribution.
  ///
  /// A realtime final may only queue a delete candidate (or end this token)
  /// while its `takeToken` equals this value.
  final int token;

  /// Pinned to the first live file seen for this take (§2.3); null until the
  /// realtime stream becomes active with a plausible fileId.
  int? fileId;

  /// The file id the device announced through `1A06` after this App's start.
  ///
  /// A device that left the previous take open can resume that pre-start file
  /// before the realtime transport switches to the file this start created.
  /// The announcement is the proof that the *next* plausible file belongs to
  /// this App take, so a background resume must not retire the token.
  int? announcedFileId;

  /// The device streamed a pre-start/older file for this take (a resume of a
  /// file left open by the previous session). Once seen, only the announced
  /// file may bind the take; do not fall back to "first plausible live file".
  bool sawBackgroundFile = false;

  bool appStopRequested = false;
  bool paused = false;
  bool interrupted = false;

  /// A device resume plan proved this App take still owns the device's file on
  /// the current link. Never journaled; cleared at every link boundary.
  bool controlProven = false;

  /// The post-start `1A06` named an id that existed before the App start. The
  /// id may have been reused: the take follows it live but never deletes or
  /// resumes it.
  bool fileIdWasPreExisting = false;

  /// Pre-start ids named by a post-start `1A06`. Kept separately because they
  /// do not consume [announcedFileId] (a real new file's announcement may
  /// still follow).
  final Set<int> preExistingAnnouncedIds = <int>{};

  /// The take identity could not be proven. Such a mirror is never delete
  /// proof even when every byte check passes.
  bool identityUnproven = false;
}

/// The next live start for this take/file continues an existing export.
///
/// Recorded by [RecorderController.resumeRecord] when the explicit resume
/// cannot re-arm the still-open stream inside 2 s (long pause). It is consumed
/// by the first matching live start and cleared by stop/start/disconnect so a
/// new take can never inherit resume semantics.
class _ResumeHint {
  const _ResumeHint({required this.takeToken, required this.fileId});

  final int? takeToken;
  final int? fileId;
}

/// One record-status frame deferred while an App start/resume `01` is in flight.
class _DeferredRecordStatus {
  const _DeferredRecordStatus({
    required this.status,
    required this.source,
    required this.isResume,
    this.fileId,
    this.durationSec,
    this.rxSeq,
  });

  final int status;
  final int? fileId;
  final int? durationSec;
  final String source;
  final bool isResume;
  final int? rxSeq;
}

/// Acknowledge gate for an in-flight App `0x18/82 01` write.
class _StartAckGate {
  _StartAckGate({
    required this.isResume,
    required this.generation,
    required this.deviceId,
  });

  final bool isResume;
  final int generation;
  final String? deviceId;
  final List<_DeferredRecordStatus> deferred = <_DeferredRecordStatus>[];
  bool tombstoned = false;

  /// True once the frame became the platform write, so a link drop while the
  /// write future is pending still leaves it possibly delivered.
  bool wireStarted = false;

  /// True when the passive link drop discarded this gate.
  bool linkDropped = false;

  /// True when an explicit teardown (forceDisconnect/unbind/dispose) discarded
  /// this gate; a late write may not re-arm the stop latch after that.
  bool tornDown = false;
}

/// One recorded delete decision plus the recorder it belongs to.
///
/// File ids are only unique per device, so the owner is stored next to the
/// status and re-checked by [RecorderController.deviceDeleteStatusForFileId].
class _DeviceDeleteStatusEntry {
  _DeviceDeleteStatusEntry({
    required this.deviceId,
    required this.status,
    this.facts,
    this.finalizedAtElapsed,
    this.takeToken,
    this.exactPath,
  });

  final String? deviceId;
  final DeviceDeleteStatus status;

  /// Whole decision snapshot backing a same-process recheck. All four fields
  /// are only stored together; any missing field leaves all of them null.
  final DeviceDeleteFacts? facts;
  final Duration? finalizedAtElapsed;
  final int? takeToken;
  final String? exactPath;
}

/// A device file whose live mirror is only missing the device's finalize tail.
///
/// Holds no delete intent of its own: it records which file to re-check after
/// the background pull, and the exact realtime `.opus` path the delete
/// candidate must point at. `manifestBytes` pins the size that was current
/// when the claim was created so an unrelated later file with the same id
/// cannot inherit it. `deviceId` pins the recorder that produced the claim:
/// file ids are only unique per device, so the same id on another recorder is
/// a different take and must never satisfy (or be deleted by) this claim.
class _OfflineDeleteClaim {
  _OfflineDeleteClaim({
    required this.deviceId,
    required this.fileId,
    required this.opusPath,
    required this.manifestBytes,
    this.takeToken = 0,
    String? exactPath,
  }) : exactPath = exactPath ?? opusPath;

  final String? deviceId;
  final int fileId;
  final String opusPath;
  final int manifestBytes;

  /// App take token that produced this claim. A later take with the same file
  /// id must never inherit the delete intent.
  final int takeToken;

  /// Exact realtime export path the claim was created for.
  final String exactPath;
}

/// Immutable disk facts for one local export path.
///
/// This is deliberately not a cached answer: [RecorderController] recomputes
/// completeness from these facts and the current device manifest every time.
/// [wavDurationMs] is null for non-WAV paths and for unreadable headers.
class _LocalFileFacts {
  const _LocalFileFacts({
    required this.length,
    required this.mtimeUs,
    required this.mtimeMs,
    required this.wavDurationMs,
    required this.wavHeaderReadAt,
  });

  final int length;
  final int mtimeUs;
  final int mtimeMs;
  final int? wavDurationMs;
  final DateTime wavHeaderReadAt;
}

/// Three-state answer for one device row's local copy.
///
/// [exact] means the local bytes are a complete copy of the current manifest,
/// [missing] that they are not, and [unknown] that this synchronous read could
/// not decide yet (a reconciliation pass resolves it later).
enum LocalCopyStatus { exact, missing, unknown }

/// Read-only snapshot of the local-copy status of every row in the inventory.
///
/// Statuses are first-wins per file id in inventory order; [missingFiles] and
/// the counters describe entries, never candidate paths. Building a view
/// schedules no work and performs no I/O of its own.
class LocalCopyView {
  /// Builds a view from parts the caller already deduplicated (first-wins per
  /// file id in inventory order) and made unmodifiable.
  LocalCopyView._parts(
    this._statuses,
    this.missingFiles,
    this._unknownCount,
  );

  final Map<int, LocalCopyStatus> _statuses;

  /// Inventory entries whose status is [LocalCopyStatus.missing].
  final List<OfflineFileEntry> missingFiles;
  final int _unknownCount;

  LocalCopyStatus statusFor(int fileId) =>
      _statuses[fileId] ?? LocalCopyStatus.missing;

  int get missingCount => missingFiles.length;

  int get unknownCount => _unknownCount;

  bool get hasUnknown => _unknownCount > 0;
}

class _LocalDirEntry {
  const _LocalDirEntry({
    required this.isFile,
    required this.length,
    required this.mtimeUs,
  });

  final bool isFile;
  final int length;
  final int mtimeUs;
}

/// Classification of a cached directory snapshot.
///
/// [listed] means the directory was listed (or its stamp is known and entries
/// may be absent); [missing] means the directory is confirmed absent or not a
/// directory; [error] means the stat or listing failed, so the snapshot makes
/// no presence claims and its entries are ignored.
enum _LocalDirStatus { listed, missing, error }

class _LocalDirSnapshot {
  const _LocalDirSnapshot({
    required this.status,
    required this.modifiedUs,
    required this.changedUs,
    required this.entries,
    required this.lastDirStatGeneration,
    required this.entriesFull,
  });

  final _LocalDirStatus status;
  final int modifiedUs;
  final int changedUs;

  /// Directory entries keyed by base name.
  ///
  /// One mutable map is owned per directory and shared across `copyWith`
  /// snapshots of that directory: precise hooks and verification staging
  /// update it in place, so one update is O(1) instead of copying the whole
  /// map. Never share an entries map between two directories.
  final Map<String, _LocalDirEntry> entries;
  final int lastDirStatGeneration;

  /// Whether [entries] is a complete listing of the directory's regular-file
  /// children.
  ///
  /// When true, an absent entry means "not a regular file here"; when false
  /// (stamp-only: a read for an absent snapshot, a precise update or a race),
  /// an absent entry is not evidence of absence.
  final bool entriesFull;

  _LocalDirSnapshot copyWith({
    _LocalDirStatus? status,
    int? modifiedUs,
    int? changedUs,
    Map<String, _LocalDirEntry>? entries,
    int? lastDirStatGeneration,
    bool? entriesFull,
  }) => _LocalDirSnapshot(
    status: status ?? this.status,
    modifiedUs: modifiedUs ?? this.modifiedUs,
    changedUs: changedUs ?? this.changedUs,
    entries: entries ?? this.entries,
    lastDirStatGeneration: lastDirStatGeneration ?? this.lastDirStatGeneration,
    entriesFull: entriesFull ?? this.entriesFull,
  );
}

/// A device file the App may delete once every guard has been re-checked.
class _DeleteCandidate {
  _DeleteCandidate({
    required this.deviceId,
    required this.fileId,
    required this.opusPath,
    required this.bytesReceived,
    required this.sequenceGaps,
    required this.resumedSession,
    required this.integritySuspect,
    required this.finalizedAtElapsed,
    this.takeToken = 0,
    String? exactPath,
    this.identityUnproven = false,
    this.fileIdWasPreExisting = false,
    this.forceProbe = false,
  }) : exactPath = exactPath ?? opusPath;

  /// Recorder that produced this candidate. The delete write only carries the
  /// file id, so a candidate must never be replayed on another device.
  final String? deviceId;
  final int fileId;
  final String opusPath;

  /// App take token that produced this candidate; `1A/10` is refused unless
  /// the journal still names it as the finalized owner of [exactPath].
  final int takeToken;

  /// Exact local export path the candidate was verified against.
  final String exactPath;

  final bool identityUnproven;
  final bool fileIdWasPreExisting;
  final int bytesReceived;
  final int sequenceGaps;
  final bool resumedSession;

  /// Monotonic time this delete intent was created (the realtime `done`, or
  /// the verified offline completion of its finalize tail).
  ///
  /// Every automatic delete only trusts a manifest byte count observed by an
  /// inventory generation that started *after* this instant: an older
  /// generation may describe the file before the device finalized it, or a
  /// different take that reused the id.
  final Duration finalizedAtElapsed;

  /// The session that produced the local copy could not prove it is one
  /// contiguous take. Carried into every pre-delete facts snapshot: a
  /// suspicious local mirror is never proof that the device file is safe to
  /// delete, even if its length currently matches the manifest.
  final bool integritySuspect;

  /// Set by a recheck whose candidate comes from a kept decision snapshot so
  /// the probe gate runs again even when the failure memory still names the
  /// unchanged file.
  final bool forceProbe;

  /// This candidate's `1A/10` write completed.
  ///
  /// Deliberately separate from "deleted": a completed write (even one whose
  /// ACK timed out) is not evidence that the device removed the file. Only a
  /// fresh inventory can clear the candidate and the row.
  bool deleteWritten = false;

  /// Completion time of [deleteWritten]'s write; the confirmation list must
  /// start after it.
  Duration? writeCompletedElapsed;

  /// Consecutive complete, empty inventories seen for this candidate. An
  /// empty list is weaker evidence than a non-empty list omitting the id.
  int emptyListConfirmations = 0;
}

/// Result of one item in the manual BLE download core.
enum _BleDownloadResult {
  downloaded,
  skipped,
  disconnected,
  recordingInUse,
  cancelled,
  failed,
}

/// Result of one `1A/10` delete write.
enum _DeleteAckStatus { ok, rejected, timeout, aborted }

/// Evidence from a fresh inventory after an auto-delete `1A/10` write.
///
/// A completed write is not a deletion. The candidate is only cleared when a
/// list that started after the write finally omits it (or two consecutive
/// complete empty lists prove the device really has nothing left).
enum _AutoDeleteEvidence {
  confirmed,

  /// The device still lists the id with exactly the bytes the Mac holds: the
  /// same file survived the write and may be written again.
  present,

  /// The device still lists the id, but with other bytes than the file the
  /// write was authorised for. The id no longer names the verified file, so
  /// the intent is revoked instead of retried.
  contradicted,

  unusable,
  retryList,
}

/// One `1A/10` acknowledgement. The packet carries no fileId, so the serial
/// lock guarantees there is at most one manual waiter at a time.
class _DeleteAck {
  const _DeleteAck(this.status);

  static const ok = _DeleteAck(_DeleteAckStatus.ok);
  static const rejected = _DeleteAck(_DeleteAckStatus.rejected);
  static const timeout = _DeleteAck(_DeleteAckStatus.timeout);
  static const aborted = _DeleteAck(_DeleteAckStatus.aborted);

  final _DeleteAckStatus status;
}

class _DeleteWriteResult {
  const _DeleteWriteResult({
    required this.ack,
    required this.writeCompletedElapsed,
  });

  final Future<_DeleteAck> ack;
  final Duration writeCompletedElapsed;
}

enum _DeviceActionKind { reset, syncTime }

/// One reset/sync command waiting for an id-only ACK.
class _PendingDeviceAction {
  const _PendingDeviceAction({
    required this.kind,
    required this.deviceId,
    required this.epoch,
    required this.startedAt,
    required this.allowDrop,
  });

  final _DeviceActionKind kind;
  final String? deviceId;
  final int epoch;
  final Duration startedAt;

  /// Reset may reboot the device and drop BLE before the ACK is delivered.
  final bool allowDrop;
}

enum _FileListResult {
  complete,
  incomplete,
  timeout,
  rejected,
  disconnected,
  writeFailed,
  skipped,
}

/// Snapshot of one device-inventory generation. The delete confirmation uses
/// [startedAtElapsed] (not a debug assert) to reject a list that predates its
/// own write.
class _FileListSnapshot {
  const _FileListSnapshot({
    required this.result,
    required this.files,
    required this.generation,
    required this.startedAtElapsed,
    required this.suspect,
    required this.deviceId,
    required this.connectionEpoch,
  });

  final _FileListResult result;
  final List<OfflineFileEntry> files;
  final int generation;
  final Duration startedAtElapsed;
  final bool suspect;

  /// Recorder and link the generation was requested on. File ids are only
  /// unique per recorder and a reconnect may face another take under the same
  /// id, so a snapshot for another recorder or link is never a manifest.
  final String? deviceId;
  final int connectionEpoch;
}

/// The manifest entry one verified inventory generation lists for a file.
class _VerifiedManifest {
  const _VerifiedManifest({
    required this.generation,
    required this.payloadBytes,
  });

  final int generation;
  final int payloadBytes;
}

/// A complete inventory generation stamped with the recorder and link that
/// issued it.
///
/// Only this form is evidence of a device file manifest for an automatic
/// delete (post-take flush, pre-start drain and recheck alike): the generation
/// must be complete and non-suspect, and it must have started after the
/// candidate's `done`, on the same device and connection epoch. The `1A/0E`
/// single-page path carries no request time, so it never produces one.
class _FreshInventory {
  const _FreshInventory({
    required this.snapshot,
    required this.deviceId,
    required this.connectionEpoch,
  });

  final _FileListSnapshot snapshot;
  final String? deviceId;
  final int connectionEpoch;
}

/// One in-flight 1B/0E inventory request. Only one may be active at a time;
/// pages are applied to the run that requested them.
class _FileListRun {
  _FileListRun({
    required this.generation,
    required this.origin,
    required this.startedAtElapsed,
    required this.requestedAtElapsed,
    required this.publish,
    required this.deviceId,
    required this.connectionEpoch,
    required this.transportEpoch,
    required this.requestedToken,
  });

  final int generation;
  final String origin;

  /// Run creation time (after any generation/quiet wait). It is the execution
  /// boundary for identity/duration observations and the delete/drain evidence
  /// boundary: a fresh manifest must have started after the candidate's `done`.
  final Duration startedAtElapsed;

  /// Time the request was enqueued (before waiting for an older generation and
  /// the quiet window). Kick eligibility uses this, so a request issued before
  /// a new take is not mistaken for one issued after it.
  final Duration requestedAtElapsed;

  /// `false` for `deleteConfirm`: accumulate the snapshot but never touch
  /// `files`, kick realtime or schedule auto-transfer.
  final bool publish;

  /// Recorder and link the request was issued on. A completed page only proves
  /// a manifest for the pre-start drain when both still match: file ids are
  /// per-device and a reconnect may face a different take under the same id.
  final String? deviceId;
  final int connectionEpoch;

  /// Transport generation at request time. A trailer from an older generation
  /// (`status0` of the previous take, or a pre-`01` request) may name the old
  /// current file; it may not supply the new take's identity/duration.
  final int transportEpoch;

  /// Current take token at request time. A page delivered after a new take was
  /// minted belongs to the old take and may not rewrite the new one.
  final int? requestedToken;
  final Map<int, OfflineFileEntry> pages = {};
  int page = 0;
  OfflineFileList? lastList;
  int? currentTransportTimestamp;
  bool suspect = false;
  bool done = false;

  /// True once the page-0 request write completed (or failed). Pages arriving
  /// before that belong to an older generation and are dropped.
  bool firstWriteDone = false;
  final Completer<_FileListSnapshot> completer = Completer<_FileListSnapshot>();
  Future<void> firstWrite = Future<void>.value();
}

/// One-shot record of the device-key cold start whose `autoRealtime`
/// inventory may supply the first file id.
///
/// It binds that fallback to one token, one request time, one plausible
/// device file-id timestamp and the ids that already existed before the take
/// (or belonged to the App take it replaced). It is never identity/duration
/// evidence and never changes [_takeBoundAtElapsed].
class _DeviceColdKickArm {
  const _DeviceColdKickArm({
    required this.token,
    required this.owner,
    required this.armedAt,
    required this.takeStartedAt,
    this.preStartIds = const <int>{},
  });

  final int token;
  final TakeOwner owner;
  final Duration armedAt;
  final DateTime takeStartedAt;

  /// File ids that may never be this take's first live file.
  ///
  /// They are either the pre-start inventory of an App start, or the file of
  /// the App take a device-boundary status-1 frame replaced. The RTC time gate
  /// alone cannot reject them because a just-finished file is often still
  /// within the device-clock tolerance.
  final Set<int> preStartIds;
}
