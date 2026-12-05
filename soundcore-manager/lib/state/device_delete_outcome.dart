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
