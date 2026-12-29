import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/ui/screens/files_screen/batch_task_view.dart';
import 'package:flutter_test/flutter_test.dart';

const _deviceKinds = <BatchTaskKind>{
  BatchTaskKind.deviceDelete,
  BatchTaskKind.bleDownload,
};
const _localKinds = <BatchTaskKind>{
  BatchTaskKind.localDelete,
  BatchTaskKind.localTranscribe,
};

void main() {
  test(
    'active controller snapshot of an owned kind wins and keeps the tab epoch',
    () {
      final owned = BatchTaskView.preparing(
        BatchTaskKind.deviceDelete,
        runEpoch: 7,
      );
      final snapshot = BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 4,
        label: 'take-a.opus',
        cancelRequested: true,
      );
      final resolved = resolveBatchTaskView(
        owned: owned,
        controllerTask: snapshot,
        kinds: _deviceKinds,
        runEpoch: 9,
      );
      expect(resolved, isNotNull);
      expect(resolved!.kind, BatchTaskKind.deviceDelete);
      expect(resolved.phase, BatchTaskPhase.running);
      expect(
        resolved.runEpoch,
        7,
        reason: 'same-kind overlay preserves the tab run epoch',
      );
      expect(resolved.index, 2);
      expect(resolved.total, 4);
      expect(resolved.label, 'take-a.opus');
      expect(resolved.cancelRequested, isTrue);
      expect(resolved.deleted, 0);
      expect(resolved.failed, 0);
      expect(resolved.failure, isNull);
      expect(resolved.canRetry, isFalse);
      expect(resolved.isActive, isTrue);
      expect(resolved.isTerminal, isFalse);
      expect(resolved.isStopCapable, isFalse);
      expect(resolved.fraction, 0.25);

      // Every active phase overlays; without a tab-owned view the passed epoch
      // is used.
      for (final phase in const [
        BatchTaskPhase.preparing,
        BatchTaskPhase.running,
        BatchTaskPhase.verifying,
      ]) {
        final overlay = resolveBatchTaskView(
          owned: null,
          controllerTask: BatchTaskSnapshot(
            kind: BatchTaskKind.bleDownload,
            phase: phase,
            index: 1,
            total: 2,
            label: 'x.opus',
          ),
          kinds: _deviceKinds,
          runEpoch: 9,
        );
        expect(overlay, isNotNull);
        expect(overlay!.kind, BatchTaskKind.bleDownload);
        expect(overlay.phase, phase);
        expect(overlay.runEpoch, 9);
        expect(overlay.isActive, isTrue);
        expect(overlay.isTerminal, isFalse);
        expect(overlay.isStopCapable, isTrue);
      }

      // The local tab accepts the same contract for its own kinds.
      final localOwned = BatchTaskView.preparing(
        BatchTaskKind.localDelete,
        runEpoch: 5,
      );
      final localOverlay = resolveBatchTaskView(
        owned: localOwned,
        controllerTask: const BatchTaskSnapshot(
          kind: BatchTaskKind.localTranscribe,
          phase: BatchTaskPhase.preparing,
        ),
        kinds: _localKinds,
        runEpoch: 12,
      );
      expect(localOverlay, isNotNull);
      expect(localOverlay!.kind, BatchTaskKind.localTranscribe);
      expect(localOverlay.phase, BatchTaskPhase.preparing);
      expect(localOverlay.runEpoch, 12);
      expect(localOverlay.isStopCapable, isTrue);
      expect(localOverlay.fraction, isNull);

      // A different-kind owned view does not lend its epoch to the overlay.
      final otherOwned = BatchTaskView.preparing(
        BatchTaskKind.bleDownload,
        runEpoch: 3,
      );
      final overOther = resolveBatchTaskView(
        owned: otherOwned,
        controllerTask: snapshot,
        kinds: _deviceKinds,
        runEpoch: 9,
      );
      expect(overOther, isNotNull);
      expect(overOther!.kind, BatchTaskKind.deviceDelete);
      expect(overOther.runEpoch, 9);

      // A terminal controller snapshot is not active, so it never wins.
      final terminalController = BatchTaskSnapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.succeeded,
        index: 4,
        total: 4,
        label: 'done',
      );
      expect(
        resolveBatchTaskView(
          owned: owned,
          controllerTask: terminalController,
          kinds: _deviceKinds,
          runEpoch: 9,
        ),
        same(owned),
      );
      expect(
        resolveBatchTaskView(
          owned: null,
          controllerTask: terminalController,
          kinds: _deviceKinds,
          runEpoch: 9,
        ),
        isNull,
      );
    },
  );

  test('controller snapshots of other kinds are ignored', () {
    final owned = BatchTaskView.preparing(
      BatchTaskKind.deviceDelete,
      runEpoch: 5,
    );
    const localSnapshot = BatchTaskSnapshot(
      kind: BatchTaskKind.localDelete,
      phase: BatchTaskPhase.running,
      index: 1,
      total: 2,
      label: 'local.opus',
    );
    expect(
      resolveBatchTaskView(
        owned: owned,
        controllerTask: localSnapshot,
        kinds: _deviceKinds,
        runEpoch: 9,
      ),
      same(owned),
    );
    const transcribeSnapshot = BatchTaskSnapshot(
      kind: BatchTaskKind.localTranscribe,
      phase: BatchTaskPhase.running,
      index: 1,
      total: 2,
      label: 'x.opus',
    );
    expect(
      resolveBatchTaskView(
        owned: owned,
        controllerTask: transcribeSnapshot,
        kinds: _deviceKinds,
        runEpoch: 9,
      ),
      same(owned),
    );
    expect(
      resolveBatchTaskView(
        owned: null,
        controllerTask: localSnapshot,
        kinds: _deviceKinds,
        runEpoch: 9,
      ),
      isNull,
    );

    // Mirror case: the local tab ignores device kinds.
    final localOwned = BatchTaskView.preparing(
      BatchTaskKind.localDelete,
      runEpoch: 4,
    );
    const deviceSnapshot = BatchTaskSnapshot(
      kind: BatchTaskKind.deviceDelete,
      phase: BatchTaskPhase.running,
      index: 1,
      total: 3,
    );
    expect(
      resolveBatchTaskView(
        owned: localOwned,
        controllerTask: deviceSnapshot,
        kinds: _localKinds,
        runEpoch: 9,
      ),
      same(localOwned),
    );
    expect(
      resolveBatchTaskView(
        owned: null,
        controllerTask: deviceSnapshot,
        kinds: _localKinds,
        runEpoch: 9,
      ),
      isNull,
    );

    // An empty kind set accepts no controller snapshot.
    expect(
      resolveBatchTaskView(
        owned: owned,
        controllerTask: localSnapshot,
        kinds: const <BatchTaskKind>{},
        runEpoch: 9,
      ),
      same(owned),
    );
  });

  test('tab owned terminal views are returned unchanged', () {
    final partial = BatchTaskView(
      kind: BatchTaskKind.deviceDelete,
      phase: BatchTaskPhase.partial,
      runEpoch: 4,
      deleted: 3,
      failed: 2,
      canRetry: true,
    );
    expect(
      resolveBatchTaskView(
        owned: partial,
        controllerTask: null,
        kinds: _deviceKinds,
        runEpoch: 9,
      ),
      same(partial),
    );
    final failedLocal = BatchTaskView(
      kind: BatchTaskKind.localDelete,
      phase: BatchTaskPhase.failed,
      runEpoch: 6,
      deleted: 1,
      failed: 2,
      canRetry: true,
    );
    expect(
      resolveBatchTaskView(
        owned: failedLocal,
        controllerTask: null,
        kinds: _localKinds,
        runEpoch: 9,
      ),
      same(failedLocal),
    );
    final succeeded = BatchTaskView(
      kind: BatchTaskKind.deviceDelete,
      phase: BatchTaskPhase.succeeded,
      runEpoch: 4,
      deleted: 3,
    );
    expect(succeeded.isActive, isFalse);
    expect(succeeded.isTerminal, isTrue);
    expect(succeeded.isStopCapable, isFalse);
    expect(succeeded.canRetry, isFalse);
    expect(succeeded.deleted, 3);
    expect(succeeded.failed, 0);
    expect(succeeded.failure, isNull);

    // preparing is active; stop capability belongs only to download and
    // transcribe.
    final preparing = BatchTaskView.preparing(
      BatchTaskKind.localDelete,
      runEpoch: 2,
    );
    expect(preparing.phase, BatchTaskPhase.preparing);
    expect(preparing.runEpoch, 2);
    expect(preparing.isActive, isTrue);
    expect(preparing.isTerminal, isFalse);
    expect(preparing.isStopCapable, isFalse);
    expect(
      BatchTaskView.preparing(BatchTaskKind.bleDownload).isStopCapable,
      isTrue,
    );
    expect(
      BatchTaskView.preparing(BatchTaskKind.localTranscribe).isStopCapable,
      isTrue,
    );
    expect(
      BatchTaskView.preparing(BatchTaskKind.deviceDelete).isStopCapable,
      isFalse,
    );

    // copyWith only changes canRetry and keeps all other fields.
    final locked = BatchTaskView(
      kind: BatchTaskKind.deviceDelete,
      phase: BatchTaskPhase.failed,
      runEpoch: 8,
      index: 0,
      total: 0,
      label: 'ignored',
      cancelRequested: false,
      deleted: 1,
      failed: 2,
      failure: DeviceDeleteFailure.locked,
      canRetry: true,
    );
    final retried = locked.copyWith(canRetry: false);
    expect(retried, isNot(locked));
    expect(retried.canRetry, isFalse);
    expect(retried.kind, locked.kind);
    expect(retried.phase, locked.phase);
    expect(retried.runEpoch, locked.runEpoch);
    expect(retried.index, locked.index);
    expect(retried.total, locked.total);
    expect(retried.label, locked.label);
    expect(retried.cancelRequested, locked.cancelRequested);
    expect(retried.deleted, locked.deleted);
    expect(retried.failed, locked.failed);
    expect(retried.failure, locked.failure);
    expect(locked.copyWith(), locked);
    expect(locked.copyWith().hashCode, locked.hashCode);
    expect(retried.copyWith(canRetry: true), locked);
    expect(retried.copyWith(canRetry: true).hashCode, locked.hashCode);
  });

  test('view fraction matches the snapshot rule', () {
    double? viewFraction(
      BatchTaskKind kind,
      BatchTaskPhase phase,
      int index,
      int total,
    ) => BatchTaskView(
      kind: kind,
      phase: phase,
      index: index,
      total: total,
    ).fraction;
    double? snapshotFraction(
      BatchTaskKind kind,
      BatchTaskPhase phase,
      int index,
      int total,
    ) => BatchTaskSnapshot(
      kind: kind,
      phase: phase,
      index: index,
      total: total,
    ).fraction;

    const cases = <(BatchTaskKind, BatchTaskPhase, int, int)>[
      (BatchTaskKind.deviceDelete, BatchTaskPhase.running, 1, 4),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.running, 3, 4),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.running, 4, 4),
      (BatchTaskKind.localDelete, BatchTaskPhase.running, 2, 3),
      (BatchTaskKind.bleDownload, BatchTaskPhase.running, 1, 4),
      (BatchTaskKind.bleDownload, BatchTaskPhase.running, 3, 4),
      (BatchTaskKind.localTranscribe, BatchTaskPhase.running, 2, 5),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.running, 0, 4),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.running, 9, 4),
      (BatchTaskKind.bleDownload, BatchTaskPhase.running, 9, 4),
      (BatchTaskKind.localTranscribe, BatchTaskPhase.running, 0, 5),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.running, 1, 0),
      (BatchTaskKind.bleDownload, BatchTaskPhase.running, 1, -2),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.preparing, 1, 4),
      (BatchTaskKind.deviceDelete, BatchTaskPhase.verifying, 1, 4),
      (BatchTaskKind.localDelete, BatchTaskPhase.succeeded, 1, 4),
      (BatchTaskKind.localDelete, BatchTaskPhase.partial, 1, 4),
      (BatchTaskKind.localDelete, BatchTaskPhase.failed, 1, 4),
      (BatchTaskKind.bleDownload, BatchTaskPhase.succeeded, 1, 4),
    ];
    for (final (kind, phase, index, total) in cases) {
      expect(
        viewFraction(kind, phase, index, total),
        snapshotFraction(kind, phase, index, total),
        reason: '$kind $phase $index/$total',
      );
    }
    expect(
      viewFraction(BatchTaskKind.deviceDelete, BatchTaskPhase.running, 1, 4),
      0.0,
    );
    expect(
      viewFraction(BatchTaskKind.deviceDelete, BatchTaskPhase.running, 3, 4),
      0.5,
    );
    expect(
      viewFraction(BatchTaskKind.localDelete, BatchTaskPhase.running, 2, 3),
      closeTo(1 / 3, 1e-9),
    );
    expect(
      viewFraction(BatchTaskKind.bleDownload, BatchTaskPhase.running, 3, 4),
      0.75,
    );
    expect(
      viewFraction(BatchTaskKind.localTranscribe, BatchTaskPhase.running, 2, 5),
      0.4,
    );
    expect(
      viewFraction(BatchTaskKind.deviceDelete, BatchTaskPhase.running, 9, 4),
      1.0,
    );
    expect(
      viewFraction(BatchTaskKind.deviceDelete, BatchTaskPhase.running, 0, 4),
      0.0,
    );
    expect(
      viewFraction(BatchTaskKind.deviceDelete, BatchTaskPhase.running, 1, 0),
      isNull,
    );
    expect(
      viewFraction(BatchTaskKind.deviceDelete, BatchTaskPhase.verifying, 1, 4),
      isNull,
    );
    expect(
      viewFraction(BatchTaskKind.localDelete, BatchTaskPhase.partial, 1, 4),
      isNull,
    );
  });
}
