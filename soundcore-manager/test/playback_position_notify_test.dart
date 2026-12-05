// P2: playback position is a narrow signal.
//
// just_audio emits `positionStream` every 16–200 ms while playing. That tick is
// only consumed by the inline transport; notifying the whole ChangeNotifier
// would rebuild every `context.watch<RecorderController>()` page, including the
// library (rescan/refilter/sort) and the shell. These tests pin the contract on
// the exact listeners `_wirePlayer` installs:
//
//   * a position tick updates `position` and `playbackPosition` only —
//     `RecorderController.addListener` must see zero notifications;
//   * player state (play/pause), duration and `processingState.completed`
//     remain global edges and still notify;
//   * a successful seek is a position-only update (dragging the slider must not
//     rebuild the library), while stop and a missing track still notify because
//     they change `playingPath`/`errorMessage` (the failed-seek branch is
//     source-review-only: the host player cannot be made to fail a seek).
//
// The real `_player` is private and the host runner cannot load audio, so the
// tests inject `PlaybackStreams`. A test-only setter would not prove anything:
// the stream below is subscribed by `_wirePlayer` itself, exactly like
// production. Each `test` here is a plain (non-widget) test with real async,
// because the audio-player platform future does not complete under the
// `testWidgets` fake-async zone; the host `AudioPlayer` is idle, so `seek`,
// `pause` and `stop` complete without a native plugin.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory stateDir;

  setUpAll(() async {
    stateDir = await Directory.systemTemp.createTemp('anker_playback_position_');
    // Keep any persisted-device lookup off the developer's real support
    // directory; harmless when the startup snapshot load is skipped.
    DeviceStore.debugFileOverride = File('${stateDir.path}/bound_device.json');
  });

  tearDownAll(() async {
    DeviceStore.debugFileOverride = null;
    try {
      await stateDir.delete(recursive: true);
    } catch (_) {}
  });

  test('a position tick never notifies ChangeNotifier watchers', () async {
    final h = _PlaybackHarness.create();
    addTearDown(h.dispose);

    var notifies = 0;
    h.controller.addListener(() => notifies++);

    // Ten samples over 1.2 s mimic just_audio's cadence. Every one must move
    // the narrow notifier and none may rebuild `context.watch` subtrees.
    for (var i = 1; i <= 10; i++) {
      h.position.add(Duration(milliseconds: 120 * i));
      await h.settle();
    }

    expect(
      notifies,
      0,
      reason:
          'a position tick is transport-only; one notify per tick rebuilds the '
          'library/shell and re-runs their catalogue filters',
    );
    expect(h.controller.position, const Duration(milliseconds: 1200));
    expect(
      h.controller.playbackPosition.value,
      const Duration(milliseconds: 1200),
      reason: 'the narrow signal must carry the same last sample',
    );
  });

  test('play and pause player-state edges still notify globally', () async {
    final h = _PlaybackHarness.create();
    addTearDown(h.dispose);

    var notifies = 0;
    h.controller.addListener(() => notifies++);

    h.playerState.add(PlayerState(true, ProcessingState.ready));
    await h.settle();
    expect(h.controller.isPlaying, isTrue);
    expect(
      notifies,
      greaterThan(0),
      reason: 'the compact player, Home subtitle and menu bar need the edge',
    );

    final beforePause = notifies;
    h.playerState.add(PlayerState(false, ProcessingState.ready));
    await h.settle();
    expect(h.controller.isPlaying, isFalse);
    expect(
      notifies,
      greaterThan(beforePause),
      reason: 'the pause edge must rebuild watchers so the icon flips',
    );
  });

  test('a duration edge still notifies globally', () async {
    final h = _PlaybackHarness.create();
    addTearDown(h.dispose);

    var notifies = 0;
    h.controller.addListener(() => notifies++);

    h.duration.add(const Duration(seconds: 61));
    await h.settle();

    expect(h.controller.duration, const Duration(seconds: 61));
    expect(
      notifies,
      greaterThan(0),
      reason: 'duration changes the total label and slider denominator',
    );
  });

  test('completion resets position through the narrow signal and notifies', () async {
    final h = _PlaybackHarness.create();
    addTearDown(h.dispose);

    h.playerState.add(PlayerState(true, ProcessingState.ready));
    h.duration.add(const Duration(seconds: 61));
    h.position.add(const Duration(seconds: 30));
    await h.settle();
    expect(h.controller.isPlaying, isTrue);
    expect(h.controller.position, const Duration(seconds: 30));

    var notifies = 0;
    h.controller.addListener(() => notifies++);

    h.processingState.add(ProcessingState.completed);
    await h.settle();

    expect(h.controller.position, Duration.zero);
    expect(
      h.controller.playbackPosition.value,
      Duration.zero,
      reason: 'completion must clear the transport channel, not just the field',
    );
    expect(h.controller.isPlaying, isFalse);
    expect(
      notifies,
      greaterThan(0),
      reason: 'completion is a state edge: the transport icon and Home header '
          'must update without another tick',
    );
  });

  test('a successful seek is position-only, never a global notify', () async {
    final h = _PlaybackHarness.create();
    addTearDown(h.dispose);

    // Seek is only meaningful for a loaded track. `playingPath` is a plain
    // field; setting it here does not notify, so the counter starts clean.
    h.controller.playingPath = '${stateDir.path}/1783917001.wav';

    var notifies = 0;
    h.controller.addListener(() => notifies++);

    await h.controller.seekTo(const Duration(seconds: 20));

    expect(
      notifies,
      0,
      reason: 'dragging the slider must not rebuild/refilter the library',
    );
    expect(h.controller.position, const Duration(seconds: 20));
    expect(
      h.controller.playbackPosition.value,
      const Duration(seconds: 20),
      reason: 'the transfer must be visible to the transport listener',
    );
  });

  test('stop, a missing track and toggle still notify globally', () async {
    final h = _PlaybackHarness.create();
    addTearDown(h.dispose);

    var notifies = 0;
    h.controller.addListener(() => notifies++);

    // stopPlayback clears playingPath/position and is a state edge.
    h.controller
      ..playingPath = '${stateDir.path}/1783917002.wav'
      ..isPlaying = true
      ..position = const Duration(seconds: 12);
    final beforeStop = notifies;
    await h.controller.stopPlayback();
    expect(h.controller.playingPath, isNull);
    expect(h.controller.position, Duration.zero);
    expect(h.controller.playbackPosition.value, Duration.zero);
    expect(notifies, greaterThan(beforeStop));

    // A missing local file must clear the stale track and surface the error.
    final beforeMissing = notifies;
    await h.controller.playExported(
      '${stateDir.path}/missing-${DateTime.now().microsecondsSinceEpoch}.wav',
    );
    expect(h.controller.playingPath, isNull);
    expect(h.controller.errorMessage, '找不到录音，请重新下载');
    expect(
      notifies,
      greaterThan(beforeMissing),
      reason: 'the row and the error banner must rebuild',
    );

    // togglePlayPause is the compact-player / transport play-pause entry: it
    // must remain a global edge (the icon and Home subtitle consume it).
    h.controller
      ..playingPath = '${stateDir.path}/1783917003.wav'
      ..isPlaying = true;
    final beforeToggle = notifies;
    await h.controller.togglePlayPause();
    expect(notifies, greaterThan(beforeToggle));

    // The rate chip label and the persisted speed come from this edge as well.
    final beforeSpeed = notifies;
    await h.controller.setPlaybackSpeed(1.5);
    expect(h.controller.playbackSpeed, 1.5);
    expect(notifies, greaterThan(beforeSpeed));
  });

  test('position writes after dispose are ignored, not thrown', () async {
    final h = _PlaybackHarness.create();
    // The controller is disposed by the test itself; only close the sources
    // afterwards, otherwise the harness would dispose the controller twice.
    addTearDown(h.closeSources);

    h.controller.dispose();
    // A late event through the real listener path (not just a field write)
    // must not reach the disposed ValueNotifier.
    h.position.add(const Duration(seconds: 5));
    await Future<void>.delayed(Duration.zero);
    expect(h.controller.position, Duration.zero);
    expect(h.controller.playbackPosition.value, Duration.zero);
    expect(
      () => h.controller.position = const Duration(seconds: 5),
      returnsNormally,
    );
    expect(h.controller.playbackPosition.value, Duration.zero);
  });
}

/// One controller wired to four broadcast streams.
///
/// All four are injected so the controller never subscribes to the real
/// `AudioPlayer` streams; that keeps notification counts deterministic (no
/// initial idle-player events leaking into a count).
class _PlaybackHarness {
  _PlaybackHarness._({
    required this.playerState,
    required this.position,
    required this.duration,
    required this.processingState,
    required this.controller,
  });

  factory _PlaybackHarness.create() {
    final playerState = StreamController<PlayerState>.broadcast();
    final position = StreamController<Duration>.broadcast();
    final duration = StreamController<Duration?>.broadcast();
    final processingState = StreamController<ProcessingState>.broadcast();
    final controller = _QuietController(
      playbackStreams: PlaybackStreams(
        playerState: playerState.stream,
        position: position.stream,
        duration: duration.stream,
        processingState: processingState.stream,
      ),
    );
    return _PlaybackHarness._(
      playerState: playerState,
      position: position,
      duration: duration,
      processingState: processingState,
      controller: controller,
    );
  }

  final StreamController<PlayerState> playerState;
  final StreamController<Duration> position;
  final StreamController<Duration?> duration;
  final StreamController<ProcessingState> processingState;
  final _QuietController controller;

  /// Let the broadcast event reach the controller's listener. A zero-delay
  /// timer runs after every pending microtask, so the stream delivery and the
  /// controller's synchronous listener have both completed.
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  Future<void> dispose() async {
    controller.dispose();
    await closeSources();
  }

  Future<void> closeSources() async {
    // `dispose` cancels its subscriptions without awaiting; one hop lets the
    // cancellations land before the sources close.
    await Future<void>.delayed(Duration.zero);
    await playerState.close();
    await position.close();
    await duration.close();
    await processingState.close();
  }
}

/// [RecorderController] without the storage refresh.
///
/// The production refresh stats every export asynchronously and later notifies;
/// that notify would be indistinguishable from a playback edge here. The
/// storage throttle has its own suite, so it is silenced for these counts.
class _QuietController extends RecorderController {
  _QuietController({required super.playbackStreams})
    : super(loadPersistedState: false);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}
