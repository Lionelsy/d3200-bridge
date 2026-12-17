// Playback load generations.
//
// `playExported` is one long async body: file checks, container probe, mux,
// `setFilePath`, `play`. Two quick row taps — or a stop while a load is still
// running — must not let the slower request publish its own track, status or
// error over the newer state, and it must never start playback after it was
// superseded.
//
// The host runner has no playable audio source, so no real timing can be
// relied on. These tests hold one request open with the injectable
// `playbackPrepareGate` seam (between the file checks and the player), then let
// a newer request — or a stop — take over and release it:
//
//   * a superseded load publishes nothing: no `playingPath`, no
//     `statusMessage`, no `errorMessage`, no `notifyListeners`, no `play()`;
//   * a stop during a load wins the same way;
//   * a dispose during a load settles without touching the UI.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/state/device_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory stateDir;

  setUpAll(() async {
    stateDir = await Directory.systemTemp.createTemp('anker_playback_gen_');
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

  /// A 44-byte WAV header with no samples.
  ///
  /// Small enough that the post-mux length probe would reject it, which keeps
  /// a buggy continuation from ever touching the (host) audio player: the
  /// assertions below can then only be satisfied by the generation guard.
  Uint8List emptyWav() {
    final bytes = Uint8List(44);
    final data = ByteData.view(bytes.buffer);
    void ascii(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        bytes[offset + i] = value.codeUnitAt(i);
      }
    }

    ascii(0, 'RIFF');
    data.setUint32(4, 36, Endian.little);
    ascii(8, 'WAVE');
    ascii(12, 'fmt ');
    data.setUint32(16, 16, Endian.little);
    data.setUint16(20, 1, Endian.little);
    data.setUint16(22, 1, Endian.little);
    data.setUint32(24, 48000, Endian.little);
    data.setUint32(28, 96000, Endian.little);
    data.setUint16(32, 2, Endian.little);
    data.setUint16(34, 16, Endian.little);
    ascii(36, 'data');
    data.setUint32(40, 0, Endian.little);
    return bytes;
  }

  Future<Directory> exportDir() async {
    final dir = await Directory.systemTemp.createTemp('anker_playback_files_');
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    });
    return dir;
  }

  test('a newer play request wins over a slower one', () async {
    final dir = await exportDir();
    final aPath = p.join(dir.path, '1783917101.wav');
    File(aPath).writeAsBytesSync(emptyWav(), flush: true);
    // Never created: the newer request ends on the missing-file branch, whose
    // copy is distinguishable from the generic playback failure.
    final bPath = p.join(dir.path, '1783917102.wav');

    final reachedA = Completer<void>();
    final releaseA = Completer<void>();
    final h = _Harness(
      gate: (path) async {
        if (path == aPath) {
          reachedA.complete();
          await releaseA.future;
        }
      },
    );
    addTearDown(h.dispose);

    final a = h.controller.playExported(aPath);
    await reachedA.future; // A is parked inside its async body
    await h.controller.playExported(bPath);
    expect(h.controller.errorMessage, '找不到录音，请重新下载');
    expect(h.controller.statusMessage, '无法播放');
    expect(h.controller.playingPath, isNull);

    var notifies = 0;
    h.controller.addListener(() => notifies++);
    releaseA.complete();
    await a;

    expect(
      h.controller.errorMessage,
      '找不到录音，请重新下载',
      reason: 'the stale load must not overwrite the newer error',
    );
    expect(h.controller.statusMessage, '无法播放');
    expect(
      h.controller.playingPath,
      isNull,
      reason: 'the stale load must not claim the transport',
    );
    expect(
      notifies,
      0,
      reason: 'a superseded load must not rebuild any watcher',
    );
  });

  test('stopPlayback supersedes an in-flight load', () async {
    final dir = await exportDir();
    final aPath = p.join(dir.path, '1783917103.wav');
    File(aPath).writeAsBytesSync(emptyWav(), flush: true);

    final reached = Completer<void>();
    final release = Completer<void>();
    final h = _Harness(
      gate: (path) async {
        reached.complete();
        await release.future;
      },
    );
    addTearDown(h.dispose);

    final a = h.controller.playExported(aPath);
    await reached.future;
    await h.controller.stopPlayback();

    // Marker state: anything the stale load publishes afterwards is visible.
    h.controller
      ..statusMessage = 'sentinel'
      ..errorMessage = null;
    var notifies = 0;
    h.controller.addListener(() => notifies++);

    release.complete();
    await a;

    expect(
      h.controller.statusMessage,
      'sentinel',
      reason: 'a load that lost to stop must not set a status line',
    );
    expect(
      h.controller.errorMessage,
      isNull,
      reason: 'stopping is not a playback failure',
    );
    expect(h.controller.playingPath, isNull);
    expect(h.controller.position, Duration.zero);
    expect(
      h.controller.playbackPosition.value,
      Duration.zero,
      reason: 'the narrow transport signal must stay clear as well',
    );
    expect(notifies, 0, reason: 'the stop already published the final state');
  });

  test('dispose during a load settles without publishing', () async {
    final dir = await exportDir();
    final aPath = p.join(dir.path, '1783917104.wav');
    File(aPath).writeAsBytesSync(emptyWav(), flush: true);

    final reached = Completer<void>();
    final release = Completer<void>();
    final h = _Harness(
      gate: (path) async {
        reached.complete();
        await release.future;
      },
    );
    addTearDown(h.closeSources);

    final a = h.controller.playExported(aPath);
    await reached.future;
    h.controller.dispose();
    release.complete();

    await expectLater(a, completes);
    expect(h.controller.playingPath, isNull);
    expect(h.controller.position, Duration.zero);
  });
}

/// One controller wired to four broadcast streams so `_wirePlayer` never
/// subscribes to the real `AudioPlayer` streams (deterministic notify counts),
/// plus the optional pre-player gate that holds one load open.
class _Harness {
  _Harness({Future<void> Function(String path)? gate})
    : playerState = StreamController<PlayerState>.broadcast(),
      position = StreamController<Duration>.broadcast(),
      duration = StreamController<Duration?>.broadcast(),
      processingState = StreamController<ProcessingState>.broadcast() {
    controller = _QuietController(
      playbackStreams: PlaybackStreams(
        playerState: playerState.stream,
        position: position.stream,
        duration: duration.stream,
        processingState: processingState.stream,
      ),
      playbackPrepareGate: gate,
    );
  }

  final StreamController<PlayerState> playerState;
  final StreamController<Duration> position;
  final StreamController<Duration?> duration;
  final StreamController<ProcessingState> processingState;
  late final _QuietController controller;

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

/// [RecorderController] without the storage refresh, whose async stat loop
/// would add notifications unrelated to playback.
class _QuietController extends RecorderController {
  _QuietController({required super.playbackStreams, super.playbackPrepareGate})
    : super(loadPersistedState: false);

  @override
  Future<void> refreshLocalStorageUsage() async {}
}
