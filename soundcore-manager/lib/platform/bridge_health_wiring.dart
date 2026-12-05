import 'package:flutter/foundation.dart';

import '../state/recorder_controller.dart';
import 'bridge_health.dart';

/// Pushes the bridge's current health into [controller] and keeps following it.
///
/// Kept separate from `main.dart` so a test can prove the wiring exists: the
/// previous tests injected health directly into the controller and stayed green
/// even when the production listener was removed.
void wireBridgeHealth(
  ValueListenable<BridgeHealth> health,
  RecorderController controller,
) {
  controller.updateBridgeHealth(health.value);
  health.addListener(() => controller.updateBridgeHealth(health.value));
}
