import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

BatchTaskSnapshot _snapshot({
  BatchTaskKind kind = BatchTaskKind.deviceDelete,
  BatchTaskPhase phase = BatchTaskPhase.running,
  int index = 1,
  int total = 4,
  String? label,
  bool cancelRequested = false,
}) => BatchTaskSnapshot(
  kind: kind,
  phase: phase,
  index: index,
  total: total,
  label: label,
  cancelRequested: cancelRequested,
);

void main() {
  test('fromProgress maps both legacy kinds to running snapshots', () {
    final download = BatchTaskSnapshot.fromProgress(
      const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 2,
        total: 5,
        label: 'take-a.opus',
        canCancel: true,
      ),
    );
    expect(download, isNotNull);
    expect(download!.kind, BatchTaskKind.bleDownload);
    expect(download.phase, BatchTaskPhase.running);
    expect(download.index, 2);
    expect(download.total, 5);
    expect(download.label, 'take-a.opus');
    expect(download.cancelRequested, isFalse);
    expect(download.isActive, isTrue);
    expect(download.isTerminal, isFalse);
    expect(download.canCancel, isTrue);

    final transcribe = BatchTaskSnapshot.fromProgress(
      const BatchProgress(
        kind: BatchProgressKind.localTranscribe,
        index: 1,
        total: 3,
        label: 'take-b.opus',
        canCancel: false,
      ),
    );
    expect(transcribe, isNotNull);
    expect(transcribe!.kind, BatchTaskKind.localTranscribe);
    expect(transcribe.phase, BatchTaskPhase.running);
    expect(transcribe.index, 1);
    expect(transcribe.total, 3);
    expect(transcribe.label, 'take-b.opus');
    expect(transcribe.cancelRequested, isFalse);
    expect(transcribe.canCancel, isTrue);

    expect(BatchTaskSnapshot.fromProgress(null), isNull);
  });

  test('fraction counts only finished items for delete kinds', () {
    double? fractionFor(BatchTaskKind kind, int index, int total) =>
        _snapshot(kind: kind, index: index, total: total).fraction;

    // The in-flight item never counts as deleted: index 1 of 4 is still 0.
    expect(fractionFor(BatchTaskKind.deviceDelete, 1, 4), 0.0);
    expect(fractionFor(BatchTaskKind.deviceDelete, 2, 4), 0.25);
    expect(fractionFor(BatchTaskKind.deviceDelete, 3, 4), 0.5);
    expect(fractionFor(BatchTaskKind.deviceDelete, 4, 4), 0.75);
    expect(fractionFor(BatchTaskKind.localDelete, 1, 3), 0.0);
    expect(fractionFor(BatchTaskKind.localDelete, 2, 3), closeTo(1 / 3, 1e-9));
    expect(fractionFor(BatchTaskKind.localDelete, 3, 3), closeTo(2 / 3, 1e-9));
  });

  test('fraction uses index over total for download and transcribe', () {
    double? fractionFor(BatchTaskKind kind, int index, int total) =>
        _snapshot(kind: kind, index: index, total: total).fraction;

    expect(fractionFor(BatchTaskKind.bleDownload, 1, 4), 0.25);
    expect(fractionFor(BatchTaskKind.bleDownload, 2, 4), 0.5);
    expect(fractionFor(BatchTaskKind.bleDownload, 4, 4), 1.0);
    expect(fractionFor(BatchTaskKind.localTranscribe, 1, 5), 0.2);
    expect(fractionFor(BatchTaskKind.localTranscribe, 2, 5), 0.4);
    expect(fractionFor(BatchTaskKind.localTranscribe, 5, 5), 1.0);
  });

  test('fraction is null off running and clamps', () {
    // Preparing and verifying are active phases but still indeterminate.
    for (final phase in const [
      BatchTaskPhase.preparing,
      BatchTaskPhase.verifying,
    ]) {
      for (final kind in BatchTaskKind.values) {
        final snapshot = _snapshot(
          kind: kind,
          phase: phase,
          index: 2,
          total: 4,
        );
        expect(snapshot.fraction, isNull, reason: '$kind $phase');
        expect(snapshot.isActive, isTrue, reason: '$kind $phase');
        expect(snapshot.isTerminal, isFalse, reason: '$kind $phase');
      }
    }
    // The three outcome phases are terminal.
    for (final phase in const [
      BatchTaskPhase.succeeded,
      BatchTaskPhase.partial,
      BatchTaskPhase.failed,
    ]) {
      for (final kind in BatchTaskKind.values) {
        final snapshot = _snapshot(
          kind: kind,
          phase: phase,
          index: 2,
          total: 4,
        );
        expect(snapshot.fraction, isNull, reason: '$kind $phase');
        expect(snapshot.isActive, isFalse, reason: '$kind $phase');
        expect(snapshot.isTerminal, isTrue, reason: '$kind $phase');
      }
    }
    expect(_snapshot(phase: BatchTaskPhase.running).isActive, isTrue);
    expect(_snapshot(phase: BatchTaskPhase.running).isTerminal, isFalse);

    // A non-positive total stays indeterminate even while running.
    expect(_snapshot(total: 0, index: 1).fraction, isNull);
    expect(
      _snapshot(kind: BatchTaskKind.bleDownload, total: 0, index: 1).fraction,
      isNull,
    );
    expect(_snapshot(total: -3, index: 1).fraction, isNull);

    // Clamped to 0..1.
    expect(
      _snapshot(kind: BatchTaskKind.deviceDelete, index: 0, total: 4).fraction,
      0.0,
    );
    expect(
      _snapshot(kind: BatchTaskKind.localDelete, index: 9, total: 4).fraction,
      1.0,
    );
    expect(
      _snapshot(kind: BatchTaskKind.bleDownload, index: 7, total: 5).fraction,
      1.0,
    );
    expect(
      _snapshot(
        kind: BatchTaskKind.localTranscribe,
        index: 0,
        total: 5,
      ).fraction,
      0.0,
    );
  });

  test('canCancel is true only for download and transcribe', () {
    for (final phase in BatchTaskPhase.values) {
      expect(
        _snapshot(kind: BatchTaskKind.deviceDelete, phase: phase).canCancel,
        isFalse,
      );
      expect(
        _snapshot(kind: BatchTaskKind.localDelete, phase: phase).canCancel,
        isFalse,
      );
      expect(
        _snapshot(kind: BatchTaskKind.bleDownload, phase: phase).canCancel,
        isTrue,
      );
      expect(
        _snapshot(kind: BatchTaskKind.localTranscribe, phase: phase).canCancel,
        isTrue,
      );
    }
  });

  test('copyWith keeps label and equality hashes all fields', () {
    const base = BatchTaskSnapshot(
      kind: BatchTaskKind.bleDownload,
      phase: BatchTaskPhase.running,
      index: 2,
      total: 5,
      label: 'take-a.opus',
      cancelRequested: false,
    );

    final moved = base.copyWith(index: 3, total: 6);
    expect(moved.index, 3);
    expect(moved.total, 6);
    expect(
      moved.label,
      'take-a.opus',
      reason: 'omitting label keeps the previous label',
    );
    expect(moved.kind, base.kind);
    expect(moved.phase, base.phase);
    expect(moved.cancelRequested, base.cancelRequested);

    expect(base.copyWith(label: 'take-b.opus').label, 'take-b.opus');
    expect(base.copyWith().label, 'take-a.opus');
    expect(base.copyWith(), base);
    expect(base.copyWith().hashCode, base.hashCode);

    final finished = base.copyWith(
      phase: BatchTaskPhase.succeeded,
      cancelRequested: true,
    );
    expect(finished.phase, BatchTaskPhase.succeeded);
    expect(finished.cancelRequested, isTrue);
    expect(finished.label, 'take-a.opus');
    expect(finished.isTerminal, isTrue);

    expect(moved, isNot(base));
    expect(
      moved,
      _snapshot(
        kind: BatchTaskKind.bleDownload,
        phase: BatchTaskPhase.running,
        index: 3,
        total: 6,
        label: 'take-a.opus',
      ),
    );
    expect(
      moved.hashCode,
      _snapshot(
        kind: BatchTaskKind.bleDownload,
        phase: BatchTaskPhase.running,
        index: 3,
        total: 6,
        label: 'take-a.opus',
      ).hashCode,
    );
  });

  test('equality and hashCode cover all six fields', () {
    const base = BatchTaskSnapshot(
      kind: BatchTaskKind.localDelete,
      phase: BatchTaskPhase.running,
      index: 1,
      total: 3,
      label: 'a.opus',
      cancelRequested: false,
    );
    const equalCopy = BatchTaskSnapshot(
      kind: BatchTaskKind.localDelete,
      phase: BatchTaskPhase.running,
      index: 1,
      total: 3,
      label: 'a.opus',
      cancelRequested: false,
    );
    expect(base, equalCopy);
    expect(base.hashCode, equalCopy.hashCode);
    expect(base == Object(), isFalse);
    final equalSet = <BatchTaskSnapshot>{};
    equalSet.add(base);
    equalSet.add(equalCopy);
    expect(equalSet, hasLength(1));

    final variants = <BatchTaskSnapshot>[
      _snapshot(
        kind: BatchTaskKind.deviceDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
        label: 'a.opus',
      ),
      _snapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.verifying,
        index: 1,
        total: 3,
        label: 'a.opus',
      ),
      _snapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 2,
        total: 3,
        label: 'a.opus',
      ),
      _snapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 4,
        label: 'a.opus',
      ),
      _snapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
        label: 'b.opus',
      ),
      _snapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
      ),
      _snapshot(
        kind: BatchTaskKind.localDelete,
        phase: BatchTaskPhase.running,
        index: 1,
        total: 3,
        label: 'a.opus',
        cancelRequested: true,
      ),
    ];
    for (final variant in variants) {
      expect(variant, isNot(base), reason: '$variant');
    }
    expect(<BatchTaskSnapshot>{
      base,
      ...variants,
    }, hasLength(variants.length + 1));
  });
}
