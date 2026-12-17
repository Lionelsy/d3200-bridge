// `RecorderController.liveInputLevel` is a narrow signal.
//
// The realtime BLE path decodes ~50 slices per second. Mirroring that into
// `notifyListeners()` would rebuild every `context.watch<RecorderController>`
// subtree (the library list, the shell, the settings page) at 10 Hz once the
// 100 ms meter windows flush. Like `playbackPosition` before it, the level is
// therefore a separate `ValueListenable`:
//
//   * feeding PCM windows must not produce a single controller notification;
//   * only the current take's transport end resets the meter — another take's
//     final must leave the visible level alone.

import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _const(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

/// [RecorderController] without the storage refresh.
///
/// The production refresh stats every export asynchronously and later notifies;
/// that notify would be indistinguishable from a level edge here. The storage
/// throttle has its own suite, so it is silenced for these counts.
class _QuietController extends RecorderController {
  _QuietController() : super(loadPersistedState: false);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('PCM windows update liveInputLevel without notifying controller '
      'listeners', () {
    final c = _QuietController();
    addTearDown(c.dispose);

    var notifies = 0;
    c.addListener(() => notifies++);

    c.handleRealtimePcmForTesting(_const(4800, 16384));

    // 16384 / 32768 = 0.5 -> -6.02 dBFS, four of the five bars.
    expect(c.liveInputLevel.value.litBars, 4);
    expect(c.liveInputLevel.value.rmsDb, closeTo(-6.02, 0.01));
    expect(
      notifies,
      0,
      reason:
          'a level window is transport-only; one notify per window rebuilds '
          'the library/shell and re-runs their catalogue filters at 10 Hz',
    );
  });

  test('a transport end for the current take resets the level', () {
    final c = _QuietController();
    addTearDown(c.dispose);

    c.handleRealtimeStateForTesting(
      const RealtimeStreamState(active: true, takeToken: 7),
    );
    c.handleRealtimePcmForTesting(_const(4800, 16384));
    expect(c.liveInputLevel.value.litBars, 4);

    c.handleRealtimeStateForTesting(
      const RealtimeStreamState(active: false, takeToken: 7),
    );

    expect(
      c.liveInputLevel.value,
      LiveLevel.silent,
      reason:
          'the hero must fall back to the static five bars once its take ends',
    );
  });

  test('a final from another take does not reset the live level', () {
    final c = _QuietController();
    addTearDown(c.dispose);

    c.handleRealtimeStateForTesting(
      const RealtimeStreamState(active: true, takeToken: 7),
    );
    c.handleRealtimePcmForTesting(_const(4800, 16384));

    // A device/background take's final is not this take's end.
    c.handleRealtimeStateForTesting(
      const RealtimeStreamState(active: false, takeToken: 8),
    );

    expect(
      c.liveInputLevel.value.litBars,
      4,
      reason: 'another take finishing says nothing about this take\'s audio',
    );
  });
}
