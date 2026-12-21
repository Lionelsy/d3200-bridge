import 'dart:async';
import 'dart:collection';

import '../l10n/app_l10n.dart';

/// Priority/lifetime class of one BLE write.
///
/// The class selects the deadline only. It never changes queue order: the
/// arbiter is strictly FIFO, so a later control frame can never overtake an
/// earlier transport frame (that is what keeps `1A/07` before `1A/11` when the
/// device is still draining the previous transfer).
enum WireClass { interactive, transport, streaming }

/// Thrown when a queued frame is dropped before it ever reaches the wire.
///
/// This happens when a job's `stillValid` guard is false by the time the job
/// becomes the head of the queue: the caller's transfer/session was cancelled
/// or superseded while the frame was waiting, so writing it would corrupt the
/// new owner's transport. The frame is *not* written; the caller must treat the
/// operation as cancelled, never as a partial success.
class WireWriteCancelled implements Exception {
  const WireWriteCancelled([this.reason]);

  /// Optional diagnostic (e.g. `'queued 1A/07 superseded'`).
  final Object? reason;

  @override
  String toString() =>
      reason == null ? 'WireWriteCancelled' : 'WireWriteCancelled($reason)';
}

/// Shared serial channel for every BLE write.
///
/// Guarantees:
///  * strict FIFO — the queue order is the wire order; nothing is reordered or
///    promoted across classes. A later `1A/11` can never push an already
///    queued `1A/07` behind it, and a later `1A/07` can never overtake a
///    queued `1A/11`;
///  * at most one platform write in flight;
///  * each queued job may carry a `stillValid` guard, evaluated immediately
///    before the platform write. A false guard drops the frame (it is removed
///    from the queue and never written) and completes it with
///    [WireWriteCancelled] — the "tombstone" used to kill a stale `1A/07`;
///  * the arbiter alone owns the deadline. A job whose deadline expires while
///    still queued is removed, so it can never be written later. A job that
///    already reached the platform cannot be cancelled; for interactive /
///    transport / streaming frames the wire is considered dead: every pending
///    job fails and [onFatal] is invoked (the owner disconnects). Background
///    writes only report failure;
///  * [failAll] abandons the queue and the in-flight job (its late completion
///    is ignored) so a disconnect cannot leave a write half-owned.
///
/// Deadlines are measured from enqueue, not from "became head": an interactive
/// stop queued behind a long streaming write must still bound the user's wait
/// (worst case [interactiveTimeout], then the link is torn down explicitly).
class WireArbiter {
  WireArbiter(
    this._write, {
    Future<void> Function()? onFatal,
    void Function(String message)? log,
    this.interactiveTimeout = const Duration(seconds: 2),
    this.transportTimeout = const Duration(seconds: 5),
    this.streamingTimeout = const Duration(seconds: 10),
    this.backgroundTimeout = const Duration(seconds: 1),
  }) : _fatalCallback = onFatal,
       _logSink = log;

  final Future<void> Function(List<int> frame) _write;
  final Future<void> Function()? _fatalCallback;
  final void Function(String message)? _logSink;

  /// `0x18/82` start/pause/stop, device_info, syncTime, the start probe.
  /// Bounded so a lost notification cannot lock the UI/recording controls.
  final Duration interactiveTimeout;

  /// Controller commands (`1B/0E`, `1A/10`, `2E/01`, `1A/11`).
  final Duration transportTimeout;

  /// Realtime `1A/07` and other streaming transport commands.
  final Duration streamingTimeout;

  /// The 15 s battery poll. Never tears the link down.
  final Duration backgroundTimeout;

  final Queue<_WireJob> _queue = Queue<_WireJob>();
  _WireJob? _active;
  bool _disposed = false;
  bool _fatalInFlight = false;

  /// True while a frame is queued or on the wire.
  bool get busy => _active != null || _queue.isNotEmpty;

  /// Queued + in-flight jobs (diagnostics / tests).
  int get pendingCount => _queue.length + (_active == null ? 0 : 1);

  bool get isDisposed => _disposed;

  /// Duration a frame of [wireClass] may spend queued + in flight.
  Duration timeoutFor(WireClass wireClass) {
    switch (wireClass) {
      case WireClass.interactive:
        return interactiveTimeout;
      case WireClass.transport:
        return transportTimeout;
      case WireClass.streaming:
        return streamingTimeout;
    }
  }

  /// Enqueue [frame] and complete when the platform write finished.
  ///
  /// [stillValid] is evaluated when the job becomes head. Returning `false`
  /// (or throwing) tombstones the frame: it is never written and the future
  /// fails with [WireWriteCancelled].
  ///
  /// [onWireStarted] runs synchronously when the frame becomes the active
  /// platform write, right before the write is invoked. A caller can use it to
  /// record that a frame could have reached the device even if a later link
  /// drop abandons the waiting future.
  ///
  /// [onWireCompleted] runs synchronously when the platform write future
  /// completes, before this job's own future completes. Callers use it to
  /// record "my request write finished" at the exact wire boundary: a response
  /// notification delivered after that point belongs to this request, while a
  /// page that is handled earlier is a stale tail from a previous generation.
  Future<void> write(
    List<int> frame, {
    WireClass wireClass = WireClass.transport,
    bool Function()? stillValid,
    void Function()? onWireStarted,
    void Function()? onWireCompleted,
  }) {
    if (_disposed) {
      return Future<void>.error(
        StateError(AppL10n.current.bleErrorChannelClosed),
      );
    }
    final job = _WireJob(
      frame,
      label: wireClass.name,
      timeout: timeoutFor(wireClass),
      fatalOnTimeout: true,
      stillValid: stillValid,
      onWireStarted: onWireStarted,
      onWireCompleted: onWireCompleted,
    );
    _enqueue(job);
    return job.completer.future;
  }

  /// Lowest-priority write: only starts when the wire is completely idle.
  ///
  /// The battery poll must neither wait behind a user command nor make one
  /// wait longer than its own [backgroundTimeout]. Returns `false` (never
  /// throws, never disconnects, never blocks) when the wire is busy, when the
  /// write fails or when the deadline expires.
  Future<bool> tryBackground(List<int> frame) {
    if (_disposed || _active != null || _queue.isNotEmpty) {
      return Future<bool>.value(false);
    }
    final job = _WireJob(
      frame,
      label: 'background',
      timeout: backgroundTimeout,
      fatalOnTimeout: false,
    );
    _enqueue(job);
    return job.completer.future.then(
      (_) => true,
      onError: (Object _) => false,
    );
  }

  /// Abandon everything: queued frames fail with [error] and an in-flight
  /// write is completed too. Its platform future may still resolve later; that
  /// completion is ignored (the arbiter no longer owns it).
  ///
  /// Used on disconnect. The arbiter stays usable afterwards: after a reconnect
  /// the owner enqueues fresh frames and they start immediately (the old link
  /// and its pending write are gone).
  void failAll(Object error) {
    _failAllJobs(error);
    _pump();
  }

  /// Permanently close the channel.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _failAllJobs(StateError(AppL10n.current.bleErrorChannelClosed));
  }

  void _enqueue(_WireJob job) {
    _queue.add(job);
    job.timer = Timer(job.timeout, () => _onDeadline(job));
    _pump();
  }

  void _pump() {
    if (_disposed) return;
    while (_active == null && _queue.isNotEmpty) {
      final job = _queue.removeFirst();
      if (job.isCompleted) continue;

      final stillValid = job.stillValid;
      if (stillValid != null) {
        bool valid;
        try {
          valid = stillValid();
        } catch (_) {
          valid = false;
        }
        if (!valid) {
          job.cancel();
          continue;
        }
      }

      _start(job);
    }
  }

  void _start(_WireJob job) {
    _active = job;
    final started = job.onWireStarted;
    if (started != null) {
      try {
        started();
      } catch (_) {
        // A lifecycle hook must never break the wire.
      }
    }
    unawaited(_run(job));
  }

  Future<void> _run(_WireJob job) async {
    try {
      await _write(job.frame);
      _finish(job);
    } catch (error, stack) {
      _finish(job, error, stack);
    }
  }

  void _finish(_WireJob job, [Object? error, StackTrace? stack]) {
    // A late completion of a job that failAll/timeout already abandoned must
    // not touch the job that now owns the wire, and must not run its
    // completion hook (the caller already saw the failure).
    if (job.isCompleted) return;
    if (identical(_active, job)) _active = null;
    job.timer?.cancel();
    job.timer = null;
    if (error == null) {
      final completed = job.onWireCompleted;
      if (completed != null) {
        try {
          completed();
        } catch (_) {
          // An ordering hook must never break the wire.
        }
      }
      job.complete();
    } else {
      job.completeError(error, stack);
    }
    _pump();
  }

  void _onDeadline(_WireJob job) {
    job.timer = null;
    if (job.isCompleted) return;

    final timeout = TimeoutException(
      'BLE write timed out (${job.label}, ${job.timeout.inMilliseconds} ms)',
      job.timeout,
    );

    if (identical(_active, job)) {
      // The platform write cannot be cancelled. Abandon it: its later
      // completion is ignored by `_finish`'s identity check.
      _active = null;
      job.completeError(timeout);
    } else if (_queue.remove(job)) {
      // Never written, and it never will be: the deadline removes the frame
      // from the queue so it cannot surface after a newer owner took over.
      job.completeError(timeout);
    } else {
      return;
    }

    if (!job.fatalOnTimeout) {
      // Background writes only report failure; the next queued job may start
      // immediately.
      _pump();
      return;
    }

    // A stuck interactive/transport/streaming frame means the wire is not
    // trustworthy any more. Fail everything else and let the owner disconnect
    // (`onFatal`); a background timeout never gets here.
    _logSink?.call(
      '[Wire] ${job.label} frame missed its '
      '${job.timeout.inMilliseconds} ms deadline — failing the wire',
    );
    _failAllJobs(timeout);
    _notifyFatal(timeout);
    _pump();
  }

  void _failAllJobs(Object error) {
    final active = _active;
    _active = null;
    if (active != null) {
      active.timer?.cancel();
      active.timer = null;
      active.completeError(error);
    }
    while (_queue.isNotEmpty) {
      final job = _queue.removeFirst();
      job.timer?.cancel();
      job.timer = null;
      job.completeError(error);
    }
  }

  void _notifyFatal(Object error) {
    final onFatal = _fatalCallback;
    if (onFatal == null || _fatalInFlight) return;
    _fatalInFlight = true;
    Future<void>.sync(onFatal).catchError((Object _) {}).whenComplete(() {
      _fatalInFlight = false;
    });
  }
}

class _WireJob {
  _WireJob(
    this.frame, {
    required this.label,
    required this.timeout,
    required this.fatalOnTimeout,
    this.stillValid,
    this.onWireStarted,
    this.onWireCompleted,
  });

  final List<int> frame;
  final String label;
  final Duration timeout;
  final bool fatalOnTimeout;
  final bool Function()? stillValid;
  final void Function()? onWireStarted;
  final void Function()? onWireCompleted;
  final Completer<void> completer = Completer<void>();
  Timer? timer;

  bool get isCompleted => completer.isCompleted;

  void complete() {
    if (!completer.isCompleted) completer.complete();
  }

  void cancel() {
    timer?.cancel();
    timer = null;
    if (!completer.isCompleted) {
      completer.completeError(const WireWriteCancelled());
    }
  }

  void completeError(Object error, [StackTrace? stack]) {
    if (!completer.isCompleted) {
      if (stack == null) {
        completer.completeError(error);
      } else {
        completer.completeError(error, stack);
      }
    }
  }
}
