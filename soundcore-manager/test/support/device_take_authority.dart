// Test-only authority overrides for [RecorderController] fakes.
//
// A widget fake that models a live or paused take with plain fields
// (`recording = true`) has no take token, so the controller's read-only rule
// would treat it as an unproven take. Mixing this in keeps the default
// (an ordinary App take the user may pause, resume and stop) and lets a test
// describe a device-button or unproven take with [controllable], [deviceTake]
// and [pausedTake]. Like the controller, the capability only applies while a
// take is active: an idle fake reports `canControlActiveTake == false`.
//
// Never override `activeTakeReadOnly` here: it stays the production
// derivation `(recording || recordingPaused) && !canControlActiveTake` so the
// fakes prove the same formula the controller uses. A class's own
// `recordingPaused` override wins over this mixin's.

import 'package:anker_recorder/state/recorder_controller.dart';

mixin DeviceTakeAuthority on RecorderController {
  /// Whether the App may pause, resume or stop the modelled take.
  bool controllable = true;

  /// Whether the modelled take was started with the recorder's button.
  bool deviceTake = false;

  /// Whether the modelled take is paused.
  bool pausedTake = false;

  @override
  bool get canControlActiveTake =>
      (recording || recordingPaused) && controllable;

  @override
  bool get isDeviceButtonTake => deviceTake && (recording || recordingPaused);

  @override
  bool get recordingPaused => pausedTake || super.recordingPaused;
}
