// Emission policy of [RealtimeBleStream.stateStream]: pure byte progress is
// merged with a leading + trailing window, while every semantic edge (session
// start/stop, file switch, sequence-gap change, refusal) is delivered at once
// and carries the newest byte count.
//
// The synchronous `state` getter is the receive-side view: it is updated on
// every slice and therefore never lags behind the throttled delivery. A
// consumer that must see every received byte (for example a settle decision
// that cannot tolerate a delayed delivery) reads `state`, not the stream.
//
// Real timers are used on purpose here: the window is the behavior under test,
// and a fake clock would only re-implement it. The injected interval keeps the
// wall-clock cost low while staying far above packet-processing time.

import 'dart:async';
import 'dart:io';

import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/crypto/device_crypto.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/app_test_root.dart';

late AppTestRoot _root;

/// Builds an RX frame whose status byte reads success.
DecodedPacket _rx(int cmdType, int cmdId, List<int> payload) {
  final length = 10 + payload.length;
  final body = <int>[
    0x09, 0xFF, 0x00, 0x00, 0x01, //
    cmdType, cmdId, length & 0xFF, length >> 8,
    ...payload,
  ];
  return DecodedPacket.fromBytes([...body, ProtocolFrame.checksum(body)]);
}

/// One plaintext 160-B Opus slice (TOC 0xbc, so no file key is needed).
DecodedPacket _plaintextSlice(int seq) {
  final payload = <int>[
    ...u32Le(seq),
    0, // flags
    0xbc,
    ...List<int>.filled(159, 0x11),
  ];
  return _rx(RxCmd.transportType, RxCmd.fileSliceId, payload);
}

/// A head frame the device refuses (a lone 0xFF marks the refusal).
DecodedPacket _refusedHead() =>
    _rx(RxCmd.transportType, RxCmd.fileHeadId, const [0xFF]);

File _export(int fileId) => File(_root.exportPath(fileId));

RealtimeBleStream _stream(
  StreamController<DecodedPacket> packets, {
  required Duration progressInterval,
}) {
  final stream = RealtimeBleStream(
    packets: packets.stream,
    write: (_) async {},
    crypto: DeviceCrypto(),
  );
  stream.progressStateInterval = progressInterval;
  return stream;
}

/// Polls [predicate] until it holds; fails the test instead of hanging.
Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_realtime_progress_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  test('byte progress is merged while the synchronous state stays current', () async {
    const fileId = 1700009001;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(
      packets,
      progressInterval: const Duration(milliseconds: 300),
    );
    final states = <RealtimeStreamState>[];
    final sub = stream.stateStream.listen(states.add);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await sub.cancel();
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    await _until(() => states.isNotEmpty, reason: 'the live edge');
    expect(states.first.active, isTrue);
    expect(
      states.first.message,
      '实时传输中…',
      reason: 'the session edge is delivered before any byte progress',
    );

    for (var seq = 0; seq < 6; seq++) {
      packets.add(_plaintextSlice(seq));
    }
    await _until(
      () => stream.state.bytesReceived == 960,
      reason: 'all six slices processed',
    );

    // The receive-side view already holds every byte while the delivered
    // copies are still inside the window.
    expect(stream.state.bytesReceived, 960);
    expect(
      states.where(
        (state) => state.messageKey == RealtimeStreamState.progressMessageKey,
      ).length,
      lessThanOrEqualTo(2),
      reason: 'only the leading progress copies were delivered so far',
    );
    expect(
      states.last.bytesReceived,
      lessThan(960),
      reason: 'the delivered stream lags the synchronous state on purpose',
    );

    await _until(
      () => states.last.bytesReceived == 960,
      reason: 'the trailing delivery of the newest byte count',
    );
    final progress = states
        .where(
          (state) => state.messageKey == RealtimeStreamState.progressMessageKey,
        )
        .toList();
    expect(
      progress.length,
      lessThanOrEqualTo(3),
      reason: 'a burst costs at most first-edge + leading + trailing deliveries',
    );
    expect(progress.last.bytesReceived, 960);

    final delivered = states.length;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(
      states.length,
      delivered,
      reason: 'a stream with no new bytes delivers nothing',
    );
  });

  test('semantic edges bypass the window and withheld progress never trails', () async {
    const fileId = 1700009002;
    const otherId = 1700009003;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(
      packets,
      progressInterval: const Duration(milliseconds: 800),
    );
    final states = <RealtimeStreamState>[];
    final sub = stream.stateStream.listen(states.add);
    final files = <File>[_export(fileId), _export(otherId)];
    for (final file in files) {
      if (await file.exists()) await file.delete();
    }
    addTearDown(() async {
      await sub.cancel();
      await stream.dispose();
      await packets.close();
      for (final file in files) {
        if (await file.exists()) await file.delete();
      }
    });

    await stream.startForFile(fileId);
    await _until(() => states.any((state) => state.active));
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);
    packets.add(_plaintextSlice(2));
    await _until(() => stream.state.bytesReceived == 480);
    expect(
      states.last.bytesReceived,
      320,
      reason: 'the third slice is held inside the window',
    );

    // A sequence break is a semantic edge: it must arrive immediately and
    // carry the newest byte count, and the held-back progress must be dropped
    // rather than replayed behind it.
    packets.add(_plaintextSlice(4));
    await _until(
      () => states.last.sequenceGaps == 1,
      reason: 'the sequence-gap edge',
    );
    expect(states.last.active, isTrue);
    expect(states.last.bytesReceived, 640);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(
      states.map((state) => state.bytesReceived),
      isNot(contains(480)),
      reason: 'the withheld progress copy is dropped, not delivered late',
    );

    // Switching files finalizes the old session and opens the new one: both
    // states are edges and must not wait for the window.
    final beforeSwitch = states.length;
    await stream.startForFile(otherId);
    await _until(
      () => states.length >= beforeSwitch + 2,
      reason: 'the switch final and the new live edge',
    );
    final switchFinal = states
        .skip(beforeSwitch)
        .firstWhere((state) => state.finalizeReason == 'switch');
    expect(switchFinal.active, isFalse);
    expect(switchFinal.fileId, fileId);
    expect(switchFinal.bytesReceived, 640);
    expect(states.last.active, isTrue);
    expect(states.last.fileId, otherId);

    // Accumulate progress on the new file, then stop with one slice still
    // held inside the window.
    final beforeStop = states.length;
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);
    final stopwatch = Stopwatch()..start();
    await stream.stop();
    await _until(
      () => states.any((state) => state.finalizeReason == 'stop'),
      timeout: const Duration(milliseconds: 400),
      reason: 'the stop final',
    );
    stopwatch.stop();
    expect(
      states.length,
      greaterThan(beforeStop),
      reason: 'the stop final is delivered without waiting for the window',
    );
    expect(
      stopwatch.elapsed,
      lessThan(const Duration(milliseconds: 600)),
      reason: 'a terminal edge is not delayed by the progress window',
    );
    expect(states.last.finalizeReason, 'stop');
    expect(states.last.active, isFalse);
    expect(
      states.last.bytesReceived,
      320,
      reason: 'the terminal state carries the newest count even though the last '
          'progress copy was still held',
    );

    final stoppedAt = states.length;
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(
      states.length,
      stoppedAt,
      reason: 'nothing trails the terminal state after the window would expire',
    );
    expect(
      states.skip(stoppedAt - 1).every((state) => !state.active),
      isTrue,
      reason: 'the session never revives after its stop final',
    );
  });

  test('a refused live request is delivered immediately with the newest bytes', () async {
    const fileId = 1700009004;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(
      packets,
      progressInterval: const Duration(milliseconds: 800),
    );
    final states = <RealtimeStreamState>[];
    final sub = stream.stateStream.listen(states.add);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await sub.cancel();
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    await _until(() => states.any((state) => state.active));
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);
    packets.add(_plaintextSlice(2));
    await _until(() => stream.state.bytesReceived == 480);

    final before = states.length;
    final stopwatch = Stopwatch()..start();
    packets.add(_refusedHead());
    await _until(
      () => states.skip(before).any((state) => state.finalizeReason == 'rejected'),
      reason: 'the refusal final',
    );
    stopwatch.stop();
    expect(
      stopwatch.elapsed,
      lessThan(const Duration(milliseconds: 600)),
      reason: 'a failure edge is not delayed by the progress window',
    );

    final refused = states
        .skip(before)
        .firstWhere((state) => state.finalizeReason == 'rejected');
    expect(refused.active, isFalse);
    expect(refused.bytesReceived, 480);
    expect(
      states
          .skip(before)
          .where(
            (state) => state.messageKey == RealtimeStreamState.progressMessageKey,
          )
          .map((state) => state.bytesReceived),
      isNot(contains(480)),
      reason: 'the held progress copy must not surface after the refusal',
    );
  });

  test('after an idle window the next progress copy leads again', () async {
    const fileId = 1700009005;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(
      packets,
      progressInterval: const Duration(milliseconds: 400),
    );
    final states = <RealtimeStreamState>[];
    final sub = stream.stateStream.listen(states.add);
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await sub.cancel();
      await stream.dispose();
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await stream.startForFile(fileId);
    await _until(() => states.any((state) => state.active));
    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);

    // Let the window expire with nothing pending: the throttle returns to idle
    // instead of holding a cadence.
    await Future<void>.delayed(const Duration(milliseconds: 500));
    final before = states.length;
    packets.add(_plaintextSlice(2));
    await _until(() => stream.state.bytesReceived == 480);
    await _until(
      () => states.length > before,
      timeout: const Duration(milliseconds: 300),
      reason: 'the next progress copy leads immediately after an idle window',
    );
    expect(states.last.bytesReceived, 480);
  });

  test('dispose drops a pending window and stays bounded', () async {
    const fileId = 1700009006;
    const interval = Duration(seconds: 5);
    final packets = StreamController<DecodedPacket>.broadcast();
    final file = _export(fileId);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    final timers = <Timer>[];
    final states = <RealtimeStreamState>[];
    await runZoned(
      () async {
        final stream = _stream(packets, progressInterval: interval);
        final sub = stream.stateStream.listen(states.add);

        await stream.startForFile(fileId);
        for (var seq = 0; seq < 3; seq++) {
          packets.add(_plaintextSlice(seq));
        }
        await _until(() => stream.state.bytesReceived == 480);

        final stopwatch = Stopwatch()..start();
        await stream.dispose().timeout(const Duration(seconds: 2));
        stopwatch.stop();
        expect(
          stopwatch.elapsed,
          lessThan(const Duration(seconds: 1)),
          reason: 'dispose must not wait for the progress window to expire',
        );
        expect(states.last.active, isFalse);
        expect(states.last.finalizeReason, 'stop');
        expect(
          timers.where((timer) => timer.isActive),
          isEmpty,
          reason: 'the pending progress window timer must be cancelled',
        );

        final delivered = states.length;
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(states.length, delivered, reason: 'no state after dispose');
        await sub.cancel();
      },
      zoneSpecification: _captureTimers(timers, interval),
    );
  });

  test('disposing an empty or already stopped session leaves no timer', () async {
    const interval = Duration(seconds: 5);
    final timers = <Timer>[];
    final packets = StreamController<DecodedPacket>.broadcast();
    final file = _export(1700009007);
    if (await file.exists()) await file.delete();
    addTearDown(() async {
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await runZoned(
      () async {
        // A session that never started.
        final empty = _stream(packets, progressInterval: interval);
        final emptyStates = <RealtimeStreamState>[];
        final emptySub = empty.stateStream.listen(emptyStates.add);
        var stopwatch = Stopwatch()..start();
        await empty.dispose().timeout(const Duration(seconds: 2));
        stopwatch.stop();
        expect(
          stopwatch.elapsed,
          lessThan(const Duration(seconds: 1)),
          reason: 'an empty session disposes immediately',
        );
        expect(
          emptyStates.every((state) => !state.active),
          isTrue,
          reason: 'an empty session never publishes an active state',
        );
        await emptySub.cancel();

        // A session that already stopped once.
        final used = _stream(packets, progressInterval: interval);
        final usedStates = <RealtimeStreamState>[];
        final usedSub = used.stateStream.listen(usedStates.add);
        await used.startForFile(1700009007);
        packets.add(_plaintextSlice(0));
        await _until(() => used.state.bytesReceived == 160);
        await used.stop();
        await _until(
          () => usedStates.any((state) => state.finalizeReason == 'stop'),
          timeout: const Duration(milliseconds: 400),
          reason: 'the stop final of the used session',
        );
        final beforeDispose = usedStates.length;
        stopwatch = Stopwatch()..start();
        await used.dispose().timeout(const Duration(seconds: 2));
        stopwatch.stop();
        expect(
          stopwatch.elapsed,
          lessThan(const Duration(seconds: 1)),
          reason: 'a stopped session disposes immediately',
        );
        expect(
          usedStates.skip(beforeDispose).where((state) => state.active),
          isEmpty,
          reason: 'the repeated stop inside dispose must not publish an active '
              'state',
        );
        expect(
          usedStates.last.finalizeReason,
          'stop',
          reason: 'the last delivered state is still the terminal one',
        );
        await usedSub.cancel();

        expect(
          timers.where((timer) => timer.isActive),
          isEmpty,
          reason: 'neither dispose may leave a progress window timer armed',
        );
      },
      zoneSpecification: _captureTimers(timers, interval),
    );
  });
}

/// Captures the one-shot timers of the injected progress interval so a test can
/// assert that dispose left none of them armed.
ZoneSpecification _captureTimers(List<Timer> sink, Duration interval) {
  return ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createTimer(zone, duration, callback);
      if (duration == interval) sink.add(timer);
      return timer;
    },
  );
}
