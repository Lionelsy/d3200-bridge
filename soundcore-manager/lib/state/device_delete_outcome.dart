/// Result types for trusted manual deletion of device-side recordings.
///
/// Deliberately pure Dart (no Flutter imports) so the delete state machine can
/// be reasoned about and tested without a widget binding.
enum DeviceDeleteFailure {
  notConnected,
  busy,
  ackRejected,
  notConfirmed,
  disconnected,
  locked,
}

class DeviceDeleteOutcome {
  const DeviceDeleteOutcome({
    required this.fileId,
    required this.deleted,
    this.failure,
  });

  final int fileId;
  final bool deleted;
  final DeviceDeleteFailure? failure;
}

class DeviceDeleteBatchOutcome {
  const DeviceDeleteBatchOutcome({
    required this.deleted,
    required this.failed,
    required this.results,
  });

  final int deleted;
  final List<int> failed;
  final List<DeviceDeleteOutcome> results;
}

/// Class of a device batch delete outcome.
enum BatchOutcomeClass { nothingToDo, succeeded, partial, failed }

/// Classifies a device batch delete outcome from its confirmed and unconfirmed
/// counts.
///
/// `deleted == 0 && unconfirmed == 0` → [BatchOutcomeClass.nothingToDo];
/// `unconfirmed == 0` → [BatchOutcomeClass.succeeded]; `deleted == 0` →
/// [BatchOutcomeClass.failed]; otherwise [BatchOutcomeClass.partial].
BatchOutcomeClass classifyBatchOutcome({
  required int deleted,
  required int unconfirmed,
}) {
  if (deleted == 0 && unconfirmed == 0) return BatchOutcomeClass.nothingToDo;
  if (unconfirmed == 0) return BatchOutcomeClass.succeeded;
  if (deleted == 0) return BatchOutcomeClass.failed;
  return BatchOutcomeClass.partial;
}

/// Failure of the unconfirmed rows.
///
/// The first [DeviceDeleteBatchOutcome.results] row per fileId wins. Returns
/// null when any unconfirmed id has no row, is marked deleted, has a null
/// failure, or when the unconfirmed rows disagree.
DeviceDeleteFailure? dominantDeviceDeleteFailure(
  DeviceDeleteBatchOutcome outcome,
) {
  final byFileId = <int, DeviceDeleteOutcome>{};
  for (final row in outcome.results) {
    byFileId.putIfAbsent(row.fileId, () => row);
  }
  DeviceDeleteFailure? dominant;
  for (final id in outcome.failed) {
    final row = byFileId[id];
    if (row == null || row.deleted) return null;
    final failure = row.failure;
    if (failure == null) return null;
    if (dominant == null) {
      dominant = failure;
    } else if (dominant != failure) {
      return null;
    }
  }
  return dominant;
}

/// Derived summary of a [DeviceDeleteBatchOutcome] for the batch task strip.
class DeviceDeleteBatchSummary {
  const DeviceDeleteBatchSummary({
    required this.outcomeClass,
    required this.deleted,
    required this.unconfirmed,
    this.dominantFailure,
  });

  final BatchOutcomeClass outcomeClass;

  /// [DeviceDeleteBatchOutcome.deleted].
  final int deleted;

  /// [DeviceDeleteBatchOutcome.failed] length.
  final int unconfirmed;

  /// Dominant failure of the unconfirmed rows, or null when mixed/unknown.
  final DeviceDeleteFailure? dominantFailure;
}

/// Derives the batch delete summary from [outcome].
DeviceDeleteBatchSummary summarizeDeviceDeleteBatch(
  DeviceDeleteBatchOutcome outcome,
) => DeviceDeleteBatchSummary(
  outcomeClass: classifyBatchOutcome(
    deleted: outcome.deleted,
    unconfirmed: outcome.failed.length,
  ),
  deleted: outcome.deleted,
  unconfirmed: outcome.failed.length,
  dominantFailure: dominantDeviceDeleteFailure(outcome),
);
