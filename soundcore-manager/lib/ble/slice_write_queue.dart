import 'dart:async';

import 'package:flutter/foundation.dart';

/// Serializes the slice writes of one BLE file pull.
///
/// A pull stops in two independent ways and they must not be conflated:
///  * stop accepting new packets — the listener gate in `BleFilePull`;
///  * cancel the write queue — used when the pull itself is cancelled or a
///    fatal error means the remaining `.part` bytes are pointless.
///
/// [cancel] never aborts the write already in flight (a `RandomAccessFile`
/// write cannot be interrupted safely); every job still queued behind it is
/// skipped, and [drained] completes only after the in-flight job finished.
/// That is what lets a normal tail drain every already-received slice while a
/// cancelled pull still stops quickly.
///
/// This class is the test seam for the tail/cancel contract; production owns
/// it through `BleFilePull`.
class SliceWriteQueue {
  SliceWriteQueue(this._onError);

  /// Called for the first failed job; must not throw. The queue cancels
  /// itself before calling back, so the remaining jobs are skipped.
  final void Function(Object error) _onError;

  Future<void> _tail = Future<void>.value();
  bool _cancelled = false;

  @visibleForTesting
  bool get isCancelled => _cancelled;

  /// Appends [job]; jobs run strictly in submission order.
  void add(Future<void> Function() job) {
    _tail = _tail.then((_) async {
      if (_cancelled) return;
      try {
        await job();
      } catch (error) {
        // One failed write already dooms the part file: do not keep writing
        // the frames queued behind it.
        _cancelled = true;
        _onError(error);
      }
    });
  }

  /// Skips every job that has not started yet. Idempotent.
  void cancel() {
    _cancelled = true;
  }

  /// Completes when every job submitted so far either ran or was skipped.
  Future<void> get drained => _tail;
}
