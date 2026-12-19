// Finalize/stop behavior of the [RealtimeBleStream.stateStream] progress
// throttle.
//
// Pure byte progress is merged with a leading + trailing window while a live
// session receives slices. Finalize detaches the session synchronously and then
// waits for the sink to flush and close; that wait must not allow a withheld
// active progress copy to escape. The pending window is dropped when finalize
// starts, while the terminal semantic state still carries the newest received
// byte count and is delivered immediately once the sink has closed.
//
// The barrier seam blocks finalize between detach and flush/close so the
// propagation window is observed deterministically instead of racing file I/O.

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

/// Polls [predicate] using only microtasks, so wall-clock timers do not fire.
Future<void> _microtasks(
  bool Function() predicate, {
  String? reason,
  int maxTurns = 100000,
}) async {
  for (var turn = 0; turn < maxTurns; turn++) {
    if (predicate()) return;
    await Future<void>.microtask(() {});
  }
  fail('microtask budget exhausted waiting for ${reason ?? 'condition'}');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_realtime_finalize_throttle_');
  });

  tearDownAll(() async {
    await removeAppTestRoot(_root);
  });

  test('stop drops withheld progress and cancels its trailing timer while '
      'the sink is closing', () async {
    const fileId = 1700010001;
    const interval = Duration(milliseconds: 800);
    final packets = StreamController<DecodedPacket>.broadcast();
    final file = _export(fileId);
    if (await file.exists()) await file.delete();

    final timers = <Timer>[];
    final states = <RealtimeStreamState>[];
    final barrierEntered = Completer<void>();
    final releaseBarrier = Completer<void>();
    RealtimeBleStream? stream;
    StreamSubscription<RealtimeStreamState>? sub;

    addTearDown(() async {
      if (!releaseBarrier.isCompleted) releaseBarrier.complete();
      if (stream != null) stream!.debugFinalizeBarrier = null;
      await sub?.cancel();
      if (stream != null) {
        try {
          await stream!.dispose().timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      await packets.close();
      if (await file.exists()) await file.delete();
    });

    await runZoned(() async {
      final s = _stream(packets, progressInterval: interval);
      stream = s;
      sub = s.stateStream.listen(states.add);

      await s.startForFile(fileId);
      await _until(
        () => states.any((state) => state.active),
        reason: 'the live edge',
      );

      packets.add(_plaintextSlice(0));
      packets.add(_plaintextSlice(1));
      packets.add(_plaintextSlice(2));
      await _until(
        () => s.state.bytesReceived == 480,
        timeout: const Duration(milliseconds: 500),
        reason: 'all three slices processed',
      );

      expect(
        states.last.bytesReceived,
        320,
        reason: 'the second progress copy leads and the third is withheld',
      );
      expect(
        states.where((state) => state.active && state.bytesReceived == 480),
        isEmpty,
        reason: 'the third slice is still held inside the window',
      );

      s.debugFinalizeBarrier = () async {
        if (!barrierEntered.isCompleted) barrierEntered.complete();
        await releaseBarrier.future;
      };

      final beforeStop = states.length;
      final stopFuture = s.stop();
      await barrierEntered.future.timeout(const Duration(seconds: 2));

      expect(
        timers.where((timer) => timer.isActive),
        isEmpty,
        reason: 'finalize cancels the pending progress window before waiting '
            'on the sink',
      );
      expect(
        states.length,
        beforeStop,
        reason: 'no state is delivered while finalize waits on the sink',
      );

      // Stay blocked past the window: an uncancelled trailing timer would
      // deliver the withheld active copy right here.
      await Future<void>.delayed(interval + const Duration(milliseconds: 150));

      expect(
        states.length,
        beforeStop,
        reason: 'the withheld active progress must not leak while the sink '
            'is closing',
      );
      expect(
        states.where((state) => state.active && state.bytesReceived == 480),
        isEmpty,
        reason: 'the old active progress copy is never delivered',
      );

      releaseBarrier.complete();
      await stopFuture.timeout(const Duration(seconds: 2));
      await _until(
        () => states.any((state) => state.finalizeReason == 'stop'),
        timeout: const Duration(milliseconds: 500),
        reason: 'the stop final',
      );

      final terminal = states.firstWhere(
        (state) => state.finalizeReason == 'stop',
      );
      expect(terminal.active, isFalse);
      expect(terminal.fileId, fileId);
      expect(
        terminal.bytesReceived,
        480,
        reason: 'the semantic final carries the newest received count',
      );
      expect(
        states.last,
        same(terminal),
        reason: 'the stop final is the last delivered state',
      );
      expect(
        states.where((state) => state.active && state.bytesReceived == 480),
        isEmpty,
        reason: 'the withheld copy never surfaces before or after the final',
      );
      s.debugFinalizeBarrier = null;
    }, zoneSpecification: _captureTimers(timers, interval));
  });

  test('switch finalize drops the old file withheld progress while its sink '
      'is closing', () async {
    const fileA = 1700010002;
    const fileB = 1700010003;
    const interval = Duration(milliseconds: 800);
    final packets = StreamController<DecodedPacket>.broadcast();
    final files = <File>[_export(fileA), _export(fileB)];
    for (final file in files) {
      if (await file.exists()) await file.delete();
    }

    final timers = <Timer>[];
    final states = <RealtimeStreamState>[];
    final barrierEntered = Completer<void>();
    final releaseBarrier = Completer<void>();
    RealtimeBleStream? stream;
    StreamSubscription<RealtimeStreamState>? sub;

    addTearDown(() async {
      if (!releaseBarrier.isCompleted) releaseBarrier.complete();
      if (stream != null) stream!.debugFinalizeBarrier = null;
      await sub?.cancel();
      if (stream != null) {
        try {
          await stream!.dispose().timeout(const Duration(seconds: 2));
        } catch (_) {}
      }
      await packets.close();
      for (final file in files) {
        if (await file.exists()) await file.delete();
      }
    });

    await runZoned(() async {
      final s = _stream(packets, progressInterval: interval);
      stream = s;
      sub = s.stateStream.listen(states.add);

      await s.startForFile(fileA);
      await _until(
        () => states.any((state) => state.active && state.fileId == fileA),
        reason: 'the live edge of the first file',
      );

      packets.add(_plaintextSlice(0));
      packets.add(_plaintextSlice(1));
      packets.add(_plaintextSlice(2));
      await _until(
        () => s.state.bytesReceived == 480,
        timeout: const Duration(milliseconds: 500),
        reason: 'all three slices processed',
      );

      expect(
        states.last.bytesReceived,
        320,
        reason: 'the second progress copy leads and the third is withheld',
      );
      expect(states.last.fileId, fileA);

      s.debugFinalizeBarrier = () async {
        if (!barrierEntered.isCompleted) barrierEntered.complete();
        await releaseBarrier.future;
      };

      final beforeSwitch = states.length;
      final switchFuture = s.startForFile(fileB);
      await barrierEntered.future.timeout(const Duration(seconds: 2));

      expect(
        timers.where((timer) => timer.isActive),
        isEmpty,
        reason: 'the switch finalize cancels the old progress window before '
            'waiting on the sink',
      );
      expect(
        states.length,
        beforeSwitch,
        reason: 'no state is delivered while the old sink is closing',
      );

      await Future<void>.delayed(interval + const Duration(milliseconds: 150));

      expect(
        states.length,
        beforeSwitch,
        reason: 'the old file withheld progress must not leak during the '
            'switch finalize',
      );
      expect(
        states.where(
          (state) =>
              state.fileId == fileA &&
              state.active &&
              state.bytesReceived == 480,
        ),
        isEmpty,
        reason: 'the old active progress copy is never delivered',
      );

      releaseBarrier.complete();
      await switchFuture.timeout(const Duration(seconds: 2));
      await _until(
        () =>
            states.any((state) => state.finalizeReason == 'switch') &&
            states.last.active &&
            states.last.fileId == fileB,
        timeout: const Duration(milliseconds: 500),
        reason: 'the switch final and the new live edge',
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
        reason: 'the old file must not own any state after its switch final',
      );
      expect(states.last.active, isTrue);
      expect(states.last.fileId, fileB);

      final stableCount = states.length;
      await Future<void>.delayed(interval + const Duration(milliseconds: 100));
      expect(
        states.length,
        stableCount,
        reason: 'the old window expiring delivers nothing',
      );
      expect(states.last.fileId, fileB);
      expect(states.last.active, isTrue);
      s.debugFinalizeBarrier = null;
    }, zoneSpecification: _captureTimers(timers, interval));
  });

  test('stop never delivers the withheld progress copy with a zero-length '
      'window', () async {
    const fileId = 1700010004;
    final packets = StreamController<DecodedPacket>.broadcast();
    final stream = _stream(packets, progressInterval: Duration.zero);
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
    await _microtasks(
      () => states.any((state) => state.active),
      reason: 'the live edge',
    );

    // Processing stays on microtasks, so the armed zero-length window cannot
    // fire before stop() begins. The reset at finalize entry is synchronous,
    // which keeps the assertion independent of timer/IO ordering.
    packets.add(_plaintextSlice(0));
    packets.add(_plaintextSlice(1));
    packets.add(_plaintextSlice(2));
    await _microtasks(
      () => stream.state.bytesReceived == 480,
      reason: 'all three slices processed',
    );
    await _microtasks(
      () => states.any(
        (state) => state.active && state.bytesReceived == 320,
      ),
      reason: 'the leading progress delivery',
    );
    expect(states.last.bytesReceived, 320);
    expect(
      states.where((state) => state.active && state.bytesReceived == 480),
      isEmpty,
      reason: 'the third slice is withheld before stop',
    );

    final stopFuture = stream.stop();
    await stopFuture.timeout(const Duration(seconds: 2));
    await _microtasks(
      () => states.any((state) => state.finalizeReason == 'stop'),
      reason: 'the stop final',
    );

    expect(
      states.where((state) => state.active && state.bytesReceived == 480),
      isEmpty,
      reason: 'the withheld active progress must not be delivered during stop',
    );
    expect(states.last.active, isFalse);
    expect(states.last.finalizeReason, 'stop');
    expect(states.last.bytesReceived, 480);
  });
}

/// Captures the one-shot timers of the injected progress interval so a test can
/// assert that finalize cancelled the pending window.
ZoneSpecification _captureTimers(List<Timer> sink, Duration interval) {
  return ZoneSpecification(
    createTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createTimer(zone, duration, callback);
      if (duration == interval) sink.add(timer);
      return timer;
    },
  );
}
