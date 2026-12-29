import '../../../state/recorder_controller.dart';

/// Tab-owned batch task view. Field meanings match [BatchTaskSnapshot]; the
/// delete kinds carry preparing/terminal state here, all active phases come
/// from controller snapshots. `runEpoch` is the tab's run identity for
/// clearing.
class BatchTaskView {
  const BatchTaskView({
    required this.kind,
    required this.phase,
    this.runEpoch = 0,
    this.index = 0,
    this.total = 0,
    this.label,
    this.cancelRequested = false,
    this.deleted = 0,
    this.failed = 0,
    this.failure,
    this.canRetry = false,
  });

  const BatchTaskView.preparing(this.kind, {this.runEpoch = 0})
    : phase = BatchTaskPhase.preparing,
      index = 0,
      total = 0,
      label = null,
      cancelRequested = false,
      deleted = 0,
      failed = 0,
      failure = null,
      canRetry = false;

  factory BatchTaskView.fromSnapshot(BatchTaskSnapshot s, {int runEpoch = 0}) =>
      BatchTaskView(
        kind: s.kind,
        phase: s.phase,
        runEpoch: runEpoch,
        index: s.index,
        total: s.total,
        label: s.label,
        cancelRequested: s.cancelRequested,
      );

  final BatchTaskKind kind;
  final BatchTaskPhase phase;
  final int runEpoch;
  final int index;
  final int total;
  final String? label;
  final bool cancelRequested;

  /// succeeded/partial/failed count reported by the outcome.
  final int deleted;

  /// Unconfirmed count (device) / failed count (local).
  final int failed;

  /// Dominant device failure on `failed`.
  final DeviceDeleteFailure? failure;

  /// Terminal delete retry permission at composition time.
  final bool canRetry;

  bool get isActive =>
      phase == BatchTaskPhase.preparing ||
      phase == BatchTaskPhase.running ||
      phase == BatchTaskPhase.verifying;

  bool get isTerminal => !isActive;

  /// Only download and transcription tasks own an abort contract.
  bool get isStopCapable =>
      kind == BatchTaskKind.bleDownload ||
      kind == BatchTaskKind.localTranscribe;

  /// Identical rule to [BatchTaskSnapshot.fraction].
  double? get fraction {
    if (phase != BatchTaskPhase.running || total <= 0) return null;
    final deleteKind =
        kind == BatchTaskKind.deviceDelete || kind == BatchTaskKind.localDelete;
    return (deleteKind ? (index - 1) / total : index / total)
        .clamp(0.0, 1.0)
        .toDouble();
  }

  BatchTaskView copyWith({bool? canRetry}) => BatchTaskView(
    kind: kind,
    phase: phase,
    runEpoch: runEpoch,
    index: index,
    total: total,
    label: label,
    cancelRequested: cancelRequested,
    deleted: deleted,
    failed: failed,
    failure: failure,
    canRetry: canRetry ?? this.canRetry,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is BatchTaskView &&
          other.kind == kind &&
          other.phase == phase &&
          other.runEpoch == runEpoch &&
          other.index == index &&
          other.total == total &&
          other.label == label &&
          other.cancelRequested == cancelRequested &&
          other.deleted == deleted &&
          other.failed == failed &&
          other.failure == failure &&
          other.canRetry == canRetry;

  @override
  int get hashCode => Object.hash(
    kind,
    phase,
    runEpoch,
    index,
    total,
    label,
    cancelRequested,
    deleted,
    failed,
    failure,
    canRetry,
  );
}

/// Active controller snapshot of an accepted kind wins; otherwise the tab-owned
/// view is returned unchanged (null when neither exists). A snapshot of a kind
/// this tab does not own is ignored. The epoch is preserved when overlaying the
/// same kind so the tab's await guard still matches.
BatchTaskView? resolveBatchTaskView({
  required BatchTaskView? owned,
  required BatchTaskSnapshot? controllerTask,
  required Set<BatchTaskKind> kinds,
  required int runEpoch,
}) {
  final controller = controllerTask;
  if (controller != null &&
      controller.isActive &&
      kinds.contains(controller.kind)) {
    return BatchTaskView.fromSnapshot(
      controller,
      runEpoch: owned != null && owned.kind == controller.kind
          ? owned.runEpoch
          : runEpoch,
    );
  }
  return owned;
}
