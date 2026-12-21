import 'dart:async';

import 'bridge_health.dart';

/// Starts [callback] after [delay].
///
/// Tests replace this with a recorder so grace periods can be fired
/// deterministically; the default implementation keeps its [Timer] so
/// [BridgeHealthNotifier.dispose] can cancel it. An injected scheduler cannot
/// be cancelled, so a late callback is ignored through the notifier's
/// generation guard.
typedef BridgeHealthSchedule =
    void Function(Duration delay, void Function() callback);

/// Receives the health snapshot that crossed the notification policy.
typedef BridgeUnhealthySink = void Function(BridgeHealth health);

const String _retryingSuffix = '（正在重试）';
const String _retryingClause = '，正在重试';

/// Stable, non-empty dedupe key for one unhealthy bridge state.
///
/// The key combines the state enums with the locale-independent copy identity
/// of the health, so unrelated causes never collide and the same failure keeps
/// one cause across retries and language switches. Legacy retry wording in
/// explicit copy is stripped so the old fixtures stay equivalent.
String bridgeUnhealthyCause(BridgeHealth health) {
  final reasonText = health.causeIdentity
      .replaceAll(_retryingSuffix, '')
      .replaceAll(_retryingClause, '');
  return '${health.state.name}|${health.failureKind.name}|'
      '${health.readbackCause.name}|$reasonText';
}

/// Turns observed bridge health into in-app unhealthy alerts.
///
/// A failed bridge notifies immediately. A ready-but-limited bridge waits for
/// [degradedGrace] so a transient partial state (helper still proving its
/// axes, or a short retry) does not alert; recovery cancels the pending alert.
/// An idle or fully ready bridge never notifies and clears the pending grace.
/// Starting a new helper keeps the already-notified cause and only cancels a
/// pending timer. Each cause alerts at most once until a full recovery resets
/// the memory.
class BridgeHealthNotifier {
  BridgeHealthNotifier({
    required BridgeUnhealthySink notify,
    this.degradedGrace = defaultDegradedGrace,
    BridgeHealthSchedule? schedule,
  }) : _notify = notify, // ignore: prefer_initializing_formals
       _schedule = schedule; // ignore: prefer_initializing_formals

  /// Default wait before a ready-but-limited bridge counts as unhealthy.
  ///
  /// Long enough to cover the helper's retry ladder and the first-launch
  /// stall after a driver replacement, short enough to still alert the user
  /// during a real problem.
  static const Duration defaultDegradedGrace = Duration(seconds: 60);

  final Duration degradedGrace;
  final BridgeUnhealthySink _notify;
  final BridgeHealthSchedule? _schedule;

  Timer? _timer;
  String? _notifiedCause;
  String? _pendingCause;
  int _generation = 0;
  bool _disposed = false;

  /// Observes one health projection. Never throws into the caller.
  void observe(BridgeHealth health) {
    if (_disposed) return;

    if (health.state == BridgeState.starting) {
      // A respawn is not evidence of recovery: keep the notified cause so the
      // same failure does not alert again after the new process proves it
      // again, but drop any grace timer that belonged to the old process.
      _cancelPending();
      return;
    }

    if (health.endToEndReady) {
      _cancelPending();
      _notifiedCause = null;
      return;
    }

    final cause = bridgeUnhealthyCause(health);

    if (health.state == BridgeState.failed) {
      _cancelPending();
      if (cause == _notifiedCause) return;
      _notifiedCause = cause;
      _deliver(health);
      return;
    }

    // Ready but not end-to-end ready: degraded or a partial projection.
    if (cause == _notifiedCause || cause == _pendingCause) return;
    _cancelPending();
    _pendingCause = cause;
    final token = ++_generation;
    void fire() {
      if (_disposed || token != _generation) return;
      _timer = null;
      _pendingCause = null;
      _notifiedCause = cause;
      _deliver(health);
    }

    final schedule = _schedule;
    if (schedule != null) {
      schedule(degradedGrace, fire);
    } else {
      _timer = Timer(degradedGrace, fire);
    }
  }

  void _cancelPending() {
    _generation++;
    _pendingCause = null;
    _timer?.cancel();
    _timer = null;
  }

  void _deliver(BridgeHealth health) {
    try {
      _notify(health);
    } catch (_) {
      // A failing sink must never escape into the health observer.
    }
  }

  /// Cancels any pending grace timer and ignores later observations.
  void dispose() {
    _disposed = true;
    _cancelPending();
  }
}
