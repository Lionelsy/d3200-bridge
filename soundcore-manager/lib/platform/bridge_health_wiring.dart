import 'package:flutter/foundation.dart';

import '../state/recorder_controller.dart';
import 'bridge_health.dart';

/// Pushes the bridge's current health into [controller] and keeps following it.
///
/// Kept separate from `main.dart` so a test can prove the wiring exists: the
/// previous tests injected health directly into the controller and stayed green
/// even when the production listener was removed.
///
/// Owns the release handle returned by [wireBridgeHealth] for one app lifetime.
///
/// The bridge service is a process-wide singleton, so a listener that is not
/// released keeps the controller alive until the process exits. This holder
/// lets the startup path, shutdown path and root widget share one idempotent
/// release point without each of them knowing whether the others ran.
class BridgeHealthRelease {
  VoidCallback? _release;
  bool _disposed = false;

  /// Whether a release handle is currently held and not yet disposed.
  bool get isRetained => _release != null;

  /// Stores [release] until [dispose]; keeping only one handle per holder
  /// prevents a second listener from silently replacing the first.
  ///
  /// A late retain after [dispose] releases immediately so the listener cannot
  /// escape the lifetime.
  void retain(VoidCallback release) {
    if (_disposed) {
      release();
      return;
    }
    if (_release != null) {
      throw StateError('Bridge health listener already retained');
    }
    _release = release;
  }

  /// Releases the held listener at most once; safe to call repeatedly or
  /// before [retain].
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    final release = _release;
    _release = null;
    release?.call();
  }
}

/// Returns an idempotent release handle that removes this listener; calling it
/// more than once is a no-op.
VoidCallback wireBridgeHealth(
  ValueListenable<BridgeHealth> health,
  RecorderController controller,
) {
  controller.updateBridgeHealth(health.value);
  void sync() => controller.updateBridgeHealth(health.value);
  health.addListener(sync);
  var released = false;
  return () {
    if (released) return;
    released = true;
    health.removeListener(sync);
  };
}
