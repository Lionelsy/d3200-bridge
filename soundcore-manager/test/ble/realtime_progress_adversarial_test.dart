// Adversarial emission cases for [RealtimeBleStream.stateStream].
//
// `realtime_progress_throttle_test.dart` covers the documented merge window
// once. This file attacks the interleavings around it: withheld progress from
// a previous file at a switch, a progress copy arriving right after a semantic
// edge while the old window would still have been open, concurrent disposals
// against a long pending window, and the production default window value.
//
// The synchronous `state` getter must stay current even while deliveries are
// held back, and no withheld copy may surface after the session it belongs to
// has been finalized.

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
    _root = await installAppTestRoot('anker_realtime_progress_adv_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  test('withheld progress from the previous file is dropped at a switch and '
      'never revives the old session', () async {
    const fileA = 1700009201;
    const fileB = 1700009202;
    const interval = Duration(milliseconds: 1000);
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets, progressInterval: interval);
    final states = <RealtimeStreamState>[];
    final sub = stream.stateStream.listen(states.add);
    final files = <File>[_export(fileA), _export(fileB)];
    for (final file in files) {
      if (await file.exists()) await file.delete();
    }
    addTearDown(() async {
      await sub.cancel();
      try {
        await stream.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
      await packets.close();
      for (final file in files) {
        if (await file.exists()) await file.delete();
      }
    });

    await stream.startForFile(fileA);
    await _until(
      () => states.any((state) => state.active && state.fileId == fileA),
      reason: 'the live edge of the first file',
    );

    packets.add(_plaintextSlice(0));
    await _until(() => stream.state.bytesReceived == 160);
    await _until(
      () => states.any(
        (state) =>
            state.active && state.fileId == fileA && state.bytesReceived == 160,
      ),
      reason: 'the first progress edge',
    );

    packets.add(_plaintextSlice(1));
    await _until(() => stream.state.bytesReceived == 320);
    await _until(
      () => states.any(
        (state) =>
            state.active && state.fileId == fileA && state.bytesReceived == 320,
      ),
      reason: 'the leading progress delivery',
    );

    packets.add(_plaintextSlice(2));
    await _until(
      () => stream.state.bytesReceived == 480,
      reason: 'the third slice processed',
    );
    expect(
      states.last.bytesReceived,
      320,
      reason: 'the third slice is held inside the window',
    );

    await stream.startForFile(fileB);
    await _until(
      () => states.any((state) => state.finalizeReason == 'switch'),
      reason: 'the switch final of the first file',
    );
    await _until(
      () => states.last.active && states.last.fileId == fileB,
      reason: 'the live edge of the second file',
    );

    final switchIndex = states.indexWhere(
      (state) => state.finalizeReason == 'switch',
    );
    final switchFinal = states[switchIndex];
    expect(switchFinal.fileId, fileA);
    expect(switchFinal.active, isFalse);
    expect(
      switchFinal.bytesReceived,
      480,
      reason: 'the switch final carries the newest received count',
    );
    expect(
      states.skip(switchIndex + 1).where((state) => state.fileId == fileA),
      isEmpty,
      reason:
          'a withheld progress copy of the old file must not surface '
          'after its switch final or the new file going live',
    );

    final stableCount = states.length;
    await Future<void>.delayed(const Duration(milliseconds: 1300));
    expect(
      states.length,
      stableCount,
      reason: 'the old window expires without delivering anything',
    );
    expect(
      states.skip(switchIndex + 1).every((state) => state.fileId == fileB),
      isTrue,
      reason: 'only the new file may own states after the switch',
    );
  });

  test(
    'progress after a semantic edge leads again instead of inheriting the old '
    'window',
    () async {
      const fileId = 1700009203;
      const interval = Duration(milliseconds: 1400);
      final packets = StreamController<DecodedPacket>.broadcast();
      final stream = _stream(packets, progressInterval: interval);
      final states = <RealtimeStreamState>[];
      final sub = stream.stateStream.listen(states.add);
      final file = _export(fileId);
      if (await file.exists()) await file.delete();
      addTearDown(() async {
        await sub.cancel();
        try {
          await stream.dispose().timeout(const Duration(seconds: 2));
        } catch (_) {}
        await packets.close();
        if (await file.exists()) await file.delete();
      });

      await stream.startForFile(fileId);
      await _until(() => states.any((state) => state.active));

      packets.add(_plaintextSlice(0));
      await _until(() => stream.state.bytesReceived == 160);
      await _until(() => states.last.bytesReceived == 160);

      packets.add(_plaintextSlice(1));
      await _until(() => stream.state.bytesReceived == 320);
      await _until(() => states.last.bytesReceived == 320);

      // Held inside the window opened by the leading progress delivery.
      packets.add(_plaintextSlice(2));
      await _until(() => stream.state.bytesReceived == 480);
      expect(states.last.bytesReceived, 320);

      // A sequence gap is a semantic edge: it is delivered at once and drops
      // the withheld 480 bytes.
      packets.add(_plaintextSlice(4));
      await _until(() => stream.state.bytesReceived == 640);
      await _until(
        () => states.any(
          (state) => state.sequenceGaps == 1 && state.bytesReceived == 640,
        ),
        reason: 'the sequence-gap edge',
      );
      expect(states.last.sequenceGaps, 1);
      expect(states.last.active, isTrue);
      expect(
        states.map((state) => state.bytesReceived),
        isNot(contains(480)),
        reason: 'the withheld copy is dropped by the edge, not delivered late',
      );

      // The edge reset the window. The next progress-only state must become
      // the new leading delivery immediately, not wait for the old timer.
      final before = states.length;
      final stopwatch = Stopwatch()..start();
      packets.add(_plaintextSlice(5));
      await _until(() => stream.state.bytesReceived == 800);
      await _until(
        () => states
            .skip(before)
            .any((state) => state.active && state.bytesReceived == 800),
        timeout: const Duration(milliseconds: 500),
        reason: 'progress leading right after the semantic edge',
      );
      stopwatch.stop();
      expect(
        stopwatch.elapsed,
        lessThan(const Duration(milliseconds: 500)),
        reason: 'the progress copy must not inherit the old throttle window',
      );
      expect(states.skip(before).last.sequenceGaps, 1);
    },
  );

  test('two concurrent disposals cancel a long pending progress window and '
      'leave no timer', () async {
    const fileId = 1700009204;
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
    await runZoned(() async {
      final stream = _stream(packets, progressInterval: interval);
      final sub = stream.stateStream.listen(states.add);

      await stream.startForFile(fileId);
      await _until(() => states.any((state) => state.active));
      for (var seq = 0; seq < 3; seq++) {
        packets.add(_plaintextSlice(seq));
      }
      await _until(() => stream.state.bytesReceived == 480);
      expect(
        states.last.bytesReceived,
        lessThan(480),
        reason: 'the newest progress copy is held inside the long window',
      );
      expect(
        timers.where((timer) => timer.isActive),
        isNotEmpty,
        reason: 'the throttle window timer is armed before dispose',
      );

      final stopwatch = Stopwatch()..start();
      await Future.wait([stream.dispose(), stream.dispose()])
          .timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: 'dispose must not wait for the progress window',
      );
      expect(stream.state.active, isFalse);
      expect(stream.state.finalizeReason, 'stop');
      expect(states.last.active, isFalse);
      expect(states.last.finalizeReason, 'stop');
      expect(
        timers.where((timer) => timer.isActive),
        isEmpty,
        reason: 'both disposals must cancel the pending window timer',
      );

      final delivered = states.length;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(states.length, delivered, reason: 'no state after dispose');
      await sub.cancel();
    }, zoneSpecification: _captureTimers(timers, interval));
  });

  test('the production progress window defaults to 100 ms', () async {
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = RealtimeBleStream(
      packets: packets.stream,
      write: (_) async {},
      crypto: DeviceCrypto(),
    );
    addTearDown(() async {
      try {
        await stream.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
      await packets.close();
    });
    expect(
      stream.progressStateInterval,
      const Duration(milliseconds: 100),
      reason: 'the progress merge window must not be shrunk or removed',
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
