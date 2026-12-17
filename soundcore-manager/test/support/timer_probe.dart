// Test-only helper that records timers created inside a zone so cancellation
// paths can be checked without relying on sleeps or a widget fake clock.

import 'dart:async';

/// Runs [body] in a zone whose timers are tracked.
///
/// Timers created by code invoked inside [run] (including async continuations)
/// remain observable through [activeTimers] until they fire or are cancelled.
class TimerProbe {
  final Set<_TrackedTimer> _tracked = <_TrackedTimer>{};
  int created = 0;

  List<Timer> get activeTimers =>
      _tracked.where((timer) => timer.isActive).toList(growable: false);

  bool get hasActiveTimers => activeTimers.isNotEmpty;

  T run<T>(T Function() body) {
    return runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          final inner = parent.createTimer(zone, duration, callback);
          final tracked = _TrackedTimer(inner, _tracked);
          _tracked.add(tracked);
          created++;
          return tracked;
        },
        createPeriodicTimer: (self, parent, zone, period, callback) {
          late final _TrackedTimer tracked;
          final inner = parent.createPeriodicTimer(
            zone,
            period,
            (timer) => callback(tracked),
          );
          tracked = _TrackedTimer(inner, _tracked);
          _tracked.add(tracked);
          created++;
          return tracked;
        },
      ),
    );
  }

  /// Cancels anything still active so a failing assertion never leaks a timer
  /// into the rest of the test process.
  void cancelAll() {
    for (final timer in activeTimers) {
      timer.cancel();
    }
    _tracked.clear();
  }
}

class _TrackedTimer implements Timer {
  _TrackedTimer(this._inner, this._owner);

  final Timer _inner;
  final Set<_TrackedTimer> _owner;

  @override
  void cancel() {
    _owner.remove(this);
    _inner.cancel();
  }

  @override
  bool get isActive => _inner.isActive;

  @override
  int get tick => _inner.tick;
}
