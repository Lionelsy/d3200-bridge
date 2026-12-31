import 'package:anker_recorder/state/recorder_controller.dart';

import 'device_take_authority.dart';

/// Inert controller used by the framework/navigation widget tests.
///
/// It only exposes presentation state; it never touches BLE, files, audio or
/// the real notification backend.
class FrameworkTestController extends RecorderController
    with DeviceTakeAuthority {
  FrameworkTestController() : super(loadPersistedState: false);

  final Map<String, RecordingViewData> views = {};
  RecordingReference? current;
  bool takeMayBeOpen = false;
  bool stopAllowed = true;

  int recordingViews = 0;
  int startCalls = 0;
  int pauseCalls = 0;
  int resumeCalls = 0;
  int stopCalls = 0;
  int scanCalls = 0;

  @override
  RecordingReference? get currentRecordingReference => current;

  @override
  RecordingViewData recordingView(RecordingReference reference) {
    recordingViews++;
    return views[reference.key] ?? super.recordingView(reference);
  }

  @override
  bool get deviceTakeMayBeOpen => takeMayBeOpen;

  @override
  bool get canStopRecording => stopAllowed && controllable;

  @override
  Future<void> refreshFilesOnTabEnter() async {}

  @override
  Future<void> refreshInfoOnDeviceTabEnter() async {}

  @override
  Future<void> startScan() async {
    scanCalls++;
  }

  @override
  Future<void> pauseRecord() async {
    pauseCalls++;
  }

  @override
  Future<void> resumeRecord() async {
    resumeCalls++;
  }

  @override
  Future<void> stopRecord() async {
    stopCalls++;
  }

  void showTake({
    bool live = false,
    bool paused = false,
    bool finalizing = false,
  }) {
    final reference = RecordingReference(sessionId: 'take-${views.length}');
    current = reference;
    recording = live;
    views[reference.key] = RecordingViewData(
      reference: reference,
      title: '当前录音',
      text: '',
      live: live,
      paused: paused,
      finalizing: finalizing,
      audioLocked: live || paused || finalizing,
    );
    notifyListeners();
  }
}
