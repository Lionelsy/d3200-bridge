import 'package:anker_recorder/state/device_delete_outcome.dart';
import 'package:flutter_test/flutter_test.dart';

DeviceDeleteOutcome _row(
  int fileId, {
  bool deleted = false,
  DeviceDeleteFailure? failure,
}) => DeviceDeleteOutcome(fileId: fileId, deleted: deleted, failure: failure);

void main() {
  test('classifyBatchOutcome covers the four outcomes', () {
    expect(
      classifyBatchOutcome(deleted: 0, unconfirmed: 0),
      BatchOutcomeClass.nothingToDo,
    );
    expect(
      classifyBatchOutcome(deleted: 2, unconfirmed: 0),
      BatchOutcomeClass.succeeded,
    );
    expect(
      classifyBatchOutcome(deleted: 3, unconfirmed: 0),
      BatchOutcomeClass.succeeded,
    );
    expect(
      classifyBatchOutcome(deleted: 1, unconfirmed: 1),
      BatchOutcomeClass.partial,
    );
    expect(
      classifyBatchOutcome(deleted: 1, unconfirmed: 2),
      BatchOutcomeClass.partial,
    );
    expect(
      classifyBatchOutcome(deleted: 0, unconfirmed: 1),
      BatchOutcomeClass.failed,
    );
    expect(
      classifyBatchOutcome(deleted: 0, unconfirmed: 2),
      BatchOutcomeClass.failed,
    );
  });

  test('dominantDeviceDeleteFailure resolves one failure and null on disagreement', () {
    // A single unconfirmed row names the failure; successful rows are ignored.
    expect(
      dominantDeviceDeleteFailure(
        DeviceDeleteBatchOutcome(
          deleted: 1,
          failed: const [2],
          results: [
            _row(1, deleted: true),
            _row(2, failure: DeviceDeleteFailure.notConfirmed),
          ],
        ),
      ),
      DeviceDeleteFailure.notConfirmed,
    );
    // Every unconfirmed row agreeing returns that failure.
    expect(
      dominantDeviceDeleteFailure(
        DeviceDeleteBatchOutcome(
          deleted: 0,
          failed: const [7, 8],
          results: [
            _row(7, failure: DeviceDeleteFailure.locked),
            _row(8, failure: DeviceDeleteFailure.locked),
          ],
        ),
      ),
      DeviceDeleteFailure.locked,
    );
    // Duplicate rows for one fileId: the first results row wins.
    expect(
      dominantDeviceDeleteFailure(
        DeviceDeleteBatchOutcome(
          deleted: 0,
          failed: const [4],
          results: [
            _row(4, failure: DeviceDeleteFailure.ackRejected),
            _row(4, failure: DeviceDeleteFailure.busy),
          ],
        ),
      ),
      DeviceDeleteFailure.ackRejected,
    );
    expect(
      dominantDeviceDeleteFailure(
        DeviceDeleteBatchOutcome(
          deleted: 0,
          failed: const [4],
          results: [
            _row(4, failure: DeviceDeleteFailure.disconnected),
            _row(4, failure: DeviceDeleteFailure.disconnected),
          ],
        ),
      ),
      DeviceDeleteFailure.disconnected,
    );
    // Unconfirmed rows disagreeing yields null.
    expect(
      dominantDeviceDeleteFailure(
        DeviceDeleteBatchOutcome(
          deleted: 0,
          failed: const [7, 8],
          results: [
            _row(7, failure: DeviceDeleteFailure.locked),
            _row(8, failure: DeviceDeleteFailure.ackRejected),
          ],
        ),
      ),
      isNull,
    );
    // Nothing unconfirmed means no dominant failure.
    expect(
      dominantDeviceDeleteFailure(
        const DeviceDeleteBatchOutcome(deleted: 2, failed: [], results: []),
      ),
      isNull,
    );
  });

  test(
    'dominantDeviceDeleteFailure rejects missing deleted or failureless rows',
    () {
      // An unconfirmed id without a results row cannot name a failure.
      expect(
        dominantDeviceDeleteFailure(
          DeviceDeleteBatchOutcome(
            deleted: 0,
            failed: const [5],
            results: [_row(1, failure: DeviceDeleteFailure.busy)],
          ),
        ),
        isNull,
      );
      // A row marked deleted cannot also be the unconfirmed failure.
      expect(
        dominantDeviceDeleteFailure(
          DeviceDeleteBatchOutcome(
            deleted: 0,
            failed: const [5],
            results: [
              _row(5, deleted: true, failure: DeviceDeleteFailure.locked),
            ],
          ),
        ),
        isNull,
      );
      // Even a later row with a failure does not rescue a deleted first row.
      expect(
        dominantDeviceDeleteFailure(
          DeviceDeleteBatchOutcome(
            deleted: 0,
            failed: const [5],
            results: [
              _row(5, deleted: true),
              _row(5, failure: DeviceDeleteFailure.locked),
            ],
          ),
        ),
        isNull,
      );
      // A non-deleted row with no failure value is rejected.
      expect(
        dominantDeviceDeleteFailure(
          DeviceDeleteBatchOutcome(
            deleted: 0,
            failed: const [5],
            results: [_row(5)],
          ),
        ),
        isNull,
      );
      // One failureless row among otherwise agreeing rows rejects the batch.
      expect(
        dominantDeviceDeleteFailure(
          DeviceDeleteBatchOutcome(
            deleted: 0,
            failed: const [5, 6],
            results: [
              _row(5, failure: DeviceDeleteFailure.locked),
              _row(6),
            ],
          ),
        ),
        isNull,
      );
    },
  );

  test('summarizeDeviceDeleteBatch derives counts and dominant failure', () {
    final partial = summarizeDeviceDeleteBatch(
      DeviceDeleteBatchOutcome(
        deleted: 2,
        failed: const [3, 4],
        results: [
          _row(1, deleted: true),
          _row(2, deleted: true),
          _row(3, failure: DeviceDeleteFailure.notConfirmed),
          _row(4, failure: DeviceDeleteFailure.notConfirmed),
          _row(9, deleted: true),
        ],
      ),
    );
    expect(partial.outcomeClass, BatchOutcomeClass.partial);
    expect(partial.deleted, 2);
    expect(partial.unconfirmed, 2);
    expect(partial.dominantFailure, DeviceDeleteFailure.notConfirmed);

    // Counts come from the outcome fields rather than a scan over results.
    final mismatch = summarizeDeviceDeleteBatch(
      DeviceDeleteBatchOutcome(
        deleted: 1,
        failed: const [4],
        results: [
          _row(1, deleted: true),
          _row(2, deleted: true),
          _row(4, failure: DeviceDeleteFailure.busy),
        ],
      ),
    );
    expect(mismatch.outcomeClass, BatchOutcomeClass.partial);
    expect(mismatch.deleted, 1);
    expect(mismatch.unconfirmed, 1);
    expect(mismatch.dominantFailure, DeviceDeleteFailure.busy);

    final succeeded = summarizeDeviceDeleteBatch(
      DeviceDeleteBatchOutcome(
        deleted: 3,
        failed: const [],
        results: [_row(1, deleted: true)],
      ),
    );
    expect(succeeded.outcomeClass, BatchOutcomeClass.succeeded);
    expect(succeeded.deleted, 3);
    expect(succeeded.unconfirmed, 0);
    expect(succeeded.dominantFailure, isNull);

    final nothing = summarizeDeviceDeleteBatch(
      const DeviceDeleteBatchOutcome(deleted: 0, failed: [], results: []),
    );
    expect(nothing.outcomeClass, BatchOutcomeClass.nothingToDo);
    expect(nothing.deleted, 0);
    expect(nothing.unconfirmed, 0);
    expect(nothing.dominantFailure, isNull);

    final mixed = summarizeDeviceDeleteBatch(
      DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: const [7, 8],
        results: [
          _row(7, failure: DeviceDeleteFailure.locked),
          _row(8, failure: DeviceDeleteFailure.ackRejected),
        ],
      ),
    );
    expect(mixed.outcomeClass, BatchOutcomeClass.failed);
    expect(mixed.deleted, 0);
    expect(mixed.unconfirmed, 2);
    expect(mixed.dominantFailure, isNull);
  });

  test('locked-only batch summarizes as failed with locked', () {
    final summary = summarizeDeviceDeleteBatch(
      DeviceDeleteBatchOutcome(
        deleted: 0,
        failed: const [11, 12],
        results: [
          _row(11, failure: DeviceDeleteFailure.locked),
          _row(12, failure: DeviceDeleteFailure.locked),
        ],
      ),
    );
    expect(summary.outcomeClass, BatchOutcomeClass.failed);
    expect(summary.deleted, 0);
    expect(summary.unconfirmed, 2);
    expect(summary.dominantFailure, DeviceDeleteFailure.locked);
    expect(
      classifyBatchOutcome(
        deleted: summary.deleted,
        unconfirmed: summary.unconfirmed,
      ),
      summary.outcomeClass,
    );
  });
}
