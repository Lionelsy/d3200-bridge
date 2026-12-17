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
