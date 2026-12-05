import 'dart:async';

/// Serializes asynchronous writes and coalesces superseded values.
///
/// The device tab persists `bound_device.json` from several fire-and-forget
/// callbacks (scan results, device_info, connect, disconnect, bind ACKs). Two
/// overlapping writes can land in the wrong order: a slow write for device A
/// may finish after the write for device B and resurrect A in the persisted
/// file.
///
/// [LatestWriteQueue] keeps at most one write in flight. A value scheduled
/// while a write is running replaces the pending slot instead of accumulating
/// behind it, so the last scheduled value is always the last one written.
/// Skipping intermediate values is safe for complete snapshots: only the final
/// state has to reach disk.
class LatestWriteQueue<T> {
  LatestWriteQueue(this._write, {this.onError});

  final Future<void> Function(T value) _write;

  /// Reports a failed write. The queue always continues with the next value;
  /// a writer may also swallow its own errors.
  final void Function(Object error, StackTrace stack)? onError;

  static const Object _empty = Object();

  Object? _pending = _empty;
  bool _writing = false;
  bool _closed = false;
  Completer<void>? _idle;

  /// Whether a write is currently in flight.
  bool get isWriting => _writing;

  /// Whether a newer value is waiting for the in-flight write to finish.
  bool get hasPending => !identical(_pending, _empty);

  /// Completes when everything scheduled so far has been written (or dropped
  /// by [close]). Already complete when the queue is idle.
  Future<void> get idle {
    if (!_writing && !hasPending) return Future<void>.value();
    return (_idle ??= Completer<void>()).future;
  }

  /// Schedules [value] as the newest state to write.
  ///
  /// When a write is already in flight this only replaces the pending value;
  /// after [close] it is a no-op.
  void schedule(T value) {
    if (_closed) return;
    _pending = value;
    if (_writing) return;
    _writing = true;
    unawaited(_drain());
  }

  /// Drops the pending value and refuses later schedules. An in-flight write
  /// is allowed to finish (file IO cannot be cancelled), but nothing new
  /// starts after it.
  Future<void> close() {
    _closed = true;
    _pending = _empty;
    if (!_writing) _completeIdle();
    return idle;
  }

  Future<void> _drain() async {
    try {
      while (!_closed && hasPending) {
        final value = _pending as T;
        _pending = _empty;
        try {
          await _write(value);
        } catch (error, stack) {
          try {
            onError?.call(error, stack);
          } catch (_) {
            // Reporting a failure must not wedge the queue either.
          }
        }
      }
    } finally {
      _writing = false;
      _completeIdle();
    }
  }

  void _completeIdle() {
    final waiter = _idle;
    _idle = null;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }
}
