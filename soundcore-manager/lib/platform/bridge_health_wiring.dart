import 'package:flutter/foundation.dart';

import '../state/recorder_controller.dart';
import 'bridge_health.dart';

/// Pushes the bridge's current health into [controller] and keeps following it.
///
/// Kept separate from `main.dart` so a test can prove the wiring exists: the
/// previous tests injected health directly into the controller and stayed green
/// even when the production listener was removed.
///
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
