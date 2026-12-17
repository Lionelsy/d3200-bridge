import 'dart:async';

import 'package:flutter/foundation.dart';

/// Leading + trailing merge over a fixed window.
///
/// The first [submit] delivers immediately and opens a window. Values offered
/// while the window is open are held back, keeping only the newest one; when
/// the window expires that newest value is delivered and a fresh window opens,
/// so a continuous producer is delivered on a fixed cadence. A window that
/// expires with nothing pending returns the throttle to idle and leaves no
/// timer armed.
class EmitThrottle<T> {
  EmitThrottle({required this.interval, required this.deliver});

  final Duration interval;
  final void Function(T value) deliver;

  Timer? _timer;
  bool _hasPending = false;
  T? _pending;
  bool _disposed = false;

  /// Whether a value is waiting for the open window to expire.
  @visibleForTesting
  bool get hasPending => _hasPending;

  /// Offers [value] for delivery.
  void submit(T value) {
    if (_disposed) return;
    if (_timer == null) {
      _hasPending = false;
      _pending = null;
      deliver(value);
      _timer = Timer(interval, _onWindowExpired);
      return;
    }
    _pending = value;
    _hasPending = true;
  }

  /// Cancels the open window and delivers the pending value, if any.
  ///
  /// No window is reopened, so the next [submit] leads immediately.
  void flushNow() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    if (!_hasPending) return;
    final value = _pending as T;
    _hasPending = false;
    _pending = null;
    deliver(value);
  }

  /// Cancels the open window and drops any pending value without delivering.
  void reset() {
    if (_disposed) return;
    _timer?.cancel();
    _timer = null;
    _hasPending = false;
    _pending = null;
  }

  /// Releases the window and makes later [submit]/[flushNow] calls no-ops.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    _hasPending = false;
    _pending = null;
  }

  void _onWindowExpired() {
    _timer = null;
    if (_disposed || !_hasPending) return;
    final value = _pending as T;
    _hasPending = false;
    _pending = null;
    deliver(value);
    if (!_disposed) {
      _timer = Timer(interval, _onWindowExpired);
    }
  }
}
