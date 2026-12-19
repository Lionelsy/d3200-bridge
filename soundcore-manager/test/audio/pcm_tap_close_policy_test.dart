// PcmTap close policy: the grace period that bounds a graceful close, the
// single-client fast path, and the case where a graceful close must be allowed
// to finish flushing.
//
// The default grace period is short on purpose (shutdown must not be held by a
// peer that stopped reading). The drain case here injects a long grace period
// and a single healthy peer, so a close that destroys too early would truncate
// the queued bytes and fail the byte-completeness assertion. No bounded-time
// assertion is made in that case: the long grace is the point of the scenario.

import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the default close grace period is bounded', () {
    expect(
      PcmTap().closeGracePeriod,
      const Duration(milliseconds: 250),
      reason: 'app shutdown must not wait on a wedged helper for long',
    );
  });

  test('a single client is written without copying the client set', () {
    final source = File('lib/audio/pcm_tap.dart').readAsStringSync();
    expect(
      source,
      contains('_clients.length == 1'),
      reason: 'the per-frame hot path must not allocate a list copy for the '
          'common single-client case',
    );
    expect(
      source,
      isNot(contains('.flush(')),
      reason: 'a per-frame flush makes the next add throw and drops the client',
    );
  });

  test(
    'a graceful close under a long grace period flushes the queued bytes',
    () async {
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          closeGracePeriod: const Duration(seconds: 5),
        ),
      );
      addTearDown(() async {
        try {
          await tap.dispose().timeout(const Duration(seconds: 6));
        } catch (_) {}
      });

      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      final received = BytesBuilder(copy: false);
      var done = false;
      final subscription = client.listen(
        received.add,
        onDone: () => done = true,
        onError: (Object _) => done = true,
      );
      expect(
        await _waitFor(
          () => tap.clientCount == 1,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'the loopback client was accepted before any write',
      );

      const chunkSize = 1024 * 1024;
      const chunks = 4;
      for (var i = 0; i < chunks; i++) {
        tap.write(Uint8List(chunkSize));
      }

      // Dispose immediately: the close must flush the queue instead of
      // destroying the connection and truncating the stream.
      await tap.dispose().timeout(const Duration(seconds: 8));

      expect(
        await _waitFor(
          () => received.length == chunkSize * chunks,
          const Duration(seconds: 6),
        ),
        isTrue,
        reason: 'every queued byte reaches the peer before the close finishes',
      );
      expect(
        await _waitFor(() => done, const Duration(seconds: 6)),
        isTrue,
        reason: 'the peer observes end-of-stream after the drained close',
      );

      await subscription.cancel();
      client.destroy();
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'the single-client fast path delivers a burst of small frames in order '
    'without dropping the client',
    () async {
      final tap = await _startTap((port) => PcmTap(port: port));
      addTearDown(() async {
        try {
          await tap.dispose().timeout(const Duration(seconds: 6));
        } catch (_) {}
      });

      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      client.setOption(SocketOption.tcpNoDelay, true);
      final received = BytesBuilder(copy: false);
      Object? error;
      var done = false;
      final subscription = client.listen(
        received.add,
        onDone: () => done = true,
        onError: (Object e) {
          error = e;
          done = true;
        },
      );
      addTearDown(() async {
        try {
          await subscription.cancel();
        } catch (_) {}
        client.destroy();
      });
      expect(
        await _waitFor(
          () => tap.clientCount == 1,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'the loopback client was accepted before any write',
      );

      const frameCount = 300;
      const frameSize = 160;
      final expected = BytesBuilder(copy: false);
      for (var frame = 0; frame < frameCount; frame++) {
        final bytes = _patternFrame(frame, frameSize);
        expected.add(bytes);
        // Synchronous burst: no await between frames, exactly like the
        // per-packet hot path.
        tap.write(bytes);
      }

      final expectedBytes = expected.takeBytes();
      expect(
        await _waitFor(
          () => received.length == expectedBytes.length,
          const Duration(seconds: 10),
        ),
        isTrue,
        reason: 'every byte of every frame reaches the single client',
      );
      expect(received.takeBytes(), expectedBytes);
      expect(
        tap.clientCount,
        1,
        reason: 'the single client must survive a burst of small frames',
      );
      expect(error, isNull);
      expect(done, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'after one of two clients leaves, the surviving client receives the next '
    'frame in full',
    () async {
      final tap = await _startTap((port) => PcmTap(port: port));
      addTearDown(() async {
        try {
          await tap.dispose().timeout(const Duration(seconds: 6));
        } catch (_) {}
      });

      final first = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      final second = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      first.setOption(SocketOption.tcpNoDelay, true);
      second.setOption(SocketOption.tcpNoDelay, true);

      final receivedFirst = BytesBuilder(copy: false);
      final receivedSecond = BytesBuilder(copy: false);
      Object? firstError;
      Object? secondError;
      var firstDone = false;
      final firstSub = first.listen(
        receivedFirst.add,
        onDone: () => firstDone = true,
        onError: (Object e) {
          firstError = e;
          firstDone = true;
        },
      );
      final secondSub = second.listen(
        receivedSecond.add,
        onError: (Object e) => secondError = e,
      );
      addTearDown(() async {
        try {
          await firstSub.cancel();
        } catch (_) {}
        try {
          await secondSub.cancel();
        } catch (_) {}
        first.destroy();
        second.destroy();
      });
      expect(
        await _waitFor(
          () => tap.clientCount == 2,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'both loopback clients were accepted before any write',
      );

      final frameA = _patternFrame(0, 160);
      tap.write(frameA);
      expect(
        await _waitFor(
          () =>
              receivedFirst.length == frameA.length &&
              receivedSecond.length == frameA.length,
          const Duration(seconds: 5),
        ),
        isTrue,
        reason: 'both clients receive the first frame',
      );
      expect(receivedFirst.toBytes(), frameA);
      expect(receivedSecond.toBytes(), frameA);

      // Drop the second client and wait until the tap has removed it, so the
      // next write runs on the single-client fast path.
      second.destroy();
      expect(
        await _waitFor(
          () => tap.clientCount == 1,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'the closed client is removed from the broadcast set',
      );

      final frameB = _patternFrame(1, 160);
      final expected = Uint8List.fromList([...frameA, ...frameB]);
      tap.write(frameB);
      expect(
        await _waitFor(
          () => receivedFirst.length == expected.length,
          const Duration(seconds: 5),
        ),
        isTrue,
        reason: 'the surviving client receives the frame written after the '
            'switch',
      );
      expect(receivedFirst.takeBytes(), expected);
      expect(firstError, isNull);
      expect(firstDone, isFalse);
      expect(
        tap.clientCount,
        1,
        reason: 'the surviving client stays connected',
      );
      // The second client was closed by the test itself; its server-side
      // removal is already asserted through the client count above.
      expect(secondError, isNull);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}

/// Builds one 160 B PCM frame whose bytes follow a deterministic pattern that
/// differs per frame, so frame loss, duplication or reordering is observable.
Uint8List _patternFrame(int frame, int size) {
  final bytes = Uint8List(size);
  for (var i = 0; i < size; i++) {
    bytes[i] = (frame + i * 7) & 0xFF;
  }
  return bytes;
}

/// Allocates a loopback TCP port chosen by the OS (bind to `port: 0`, read the
/// assigned port, release it so [PcmTap] can bind it). Never the production
/// port.
Future<int> _allocatePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

Future<PcmTap> _startTap(PcmTap Function(int port) build) async {
  Object? lastFailure;
  for (var attempt = 0; attempt < 5; attempt++) {
    final port = await _allocatePort();
    if (port == PcmTap.defaultPort) continue;
    final tap = build(port);
    await tap.start();
    if (tap.enabled) return tap;
    lastFailure = 'bind failed on allocated port $port';
    await tap.dispose();
  }
  fail('could not start PcmTap on an OS-allocated port: $lastFailure');
}

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}
