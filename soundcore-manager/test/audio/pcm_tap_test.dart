import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:anker_recorder/audio/pcm_tap.dart';

void main() {
  test('PcmTap with the default port is inert under flutter test', () async {
    // Assert the harness signal before touching a socket, so this test can
    // never bind the production port by accident.
    expect(Platform.environment['FLUTTER_TEST'], 'true');
    final tap = PcmTap();
    expect(tap.port, PcmTap.defaultPort);
    await tap.start();
    expect(tap.enabled, isFalse);
    expect(tap.clientCount, 0);
    // A second start stays a no-op as well.
    await tap.start();
    expect(tap.enabled, isFalse);
    await tap.dispose();
  });

  test('PcmTap keeps a connected client and delivers PCM', () async {
    // Ports are allocated by the OS per test: a fixed test port (17891/17892/
    // 17893) collides with a leftover run or a parallel process, and PcmTap's
    // bind failure is silent, which turns that into a confusing timeout.
    final bound = await _startTap();
    final tap = bound.tap;
    expect(tap.port, isNot(PcmTap.defaultPort));
    expect(tap.enabled, isTrue);

    final client = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final received = BytesBuilder(copy: false);
    final sub = client.listen(received.add);

    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(tap.clientCount, 1);

    tap.write(Uint8List.fromList(List<int>.filled(640, 1)));
    // Rapid successive writes must not drop the client via flush() re-entry.
    for (var i = 0; i < 100; i++) {
      tap.write(Uint8List.fromList(List<int>.filled(640, i)));
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));

    // ignore: avoid_print
    print('clients=${tap.clientCount} received=${received.length}');
    expect(tap.clientCount, 1);
    expect(received.length, 101 * 640);

    await sub.cancel();
    client.destroy();
    await tap.dispose();
  });

  test('dispose is bounded when a client never reads', () async {
    final bound = await _startTap();
    final tap = bound.tap;
    // A raw client that never listens: the tap's send path piles up behind it
    // and a plain graceful close would wait forever.
    final stuck = await RawSocket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    addTearDown(() async {
      try {
        await stuck.close().timeout(const Duration(seconds: 3));
      } catch (_) {
        // Already gone.
      }
    });
    expect(
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)),
      isTrue,
      reason: 'the loopback client connected',
    );
    // Far more than a loopback receive buffer can absorb, so the peer is
    // genuinely wedged: its window is closed and the tap's queue cannot drain.
    for (var i = 0; i < 16; i++) {
      tap.write(Uint8List(1024 * 1024));
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(tap.clientCount, 1, reason: 'the wedged peer is still connected');

    final stopwatch = Stopwatch()..start();
    await tap.dispose().timeout(const Duration(seconds: 2));
    stopwatch.stop();

    expect(tap.enabled, isFalse);
    expect(tap.clientCount, 0);
    expect(
      stopwatch.elapsed,
      lessThan(const Duration(seconds: 1)),
      reason: 'a wedged peer is destroyed at the grace-period bound instead of '
          'blocking the app shutdown',
    );
  });

  test('PcmTap keeps an nc -d client', () async {
    final bound = await _startTap();
    final tap = bound.tap;
    final nc = await Process.start('nc', ['-d', '127.0.0.1', '${bound.port}']);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    // ignore: avoid_print
    print('after nc: clients=${tap.clientCount}');
    tap.write(Uint8List.fromList(List<int>.filled(640, 2)));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // ignore: avoid_print
    print('after write: clients=${tap.clientCount}');
    expect(tap.clientCount, 1);
    nc.kill();
    await tap.dispose();
  });

  test('a peer that half-closes its write side is dropped at EOF', () async {
    final bound = await _startTap();
    final tap = bound.tap;
    final client = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final clientSub = client.listen((_) {});
    expect(
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)),
      isTrue,
      reason: 'the loopback client connected',
    );

    // FIN on the client's write side only. A tap that never reads from its
    // clients cannot observe this: the connection stays in CLOSE_WAIT, the
    // broadcast set keeps growing and the 1 Hz backlog watchdog never stops.
    await client.close();
    expect(
      await _waitFor(() => tap.clientCount == 0, const Duration(seconds: 3)),
      isTrue,
      reason: 'EOF must remove the client through the single reclamation path',
    );

    // Reclamation must not break the broadcast for the next client.
    final fresh = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final received = BytesBuilder(copy: false);
    final freshSub = fresh.listen(received.add);
    expect(
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)),
      isTrue,
      reason: 'a fresh client must join the broadcast set',
    );
    tap.write(Uint8List.fromList(List<int>.filled(640, 7)));
    expect(
      await _waitFor(() => received.length == 640, const Duration(seconds: 3)),
      isTrue,
      reason: 'a new client must still receive PCM after a reclamation',
    );

    await freshSub.cancel();
    fresh.destroy();
    await clientSub.cancel();
    client.destroy();
    await tap.dispose();
  });

  test('the backlog watchdog stops when the last client leaves at EOF', () async {
    var polls = 0;
    final bound = await _startTap(
      build: (port) => PcmTap(
        port: port,
        slowClientProbeInterval: const Duration(milliseconds: 10),
        logSink: (_) {},
        readPendingBytesOverride: (_) {
          polls++;
          return 0;
        },
      ),
    );
    final tap = bound.tap;
    final client = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final sub = client.listen((_) {});
    expect(
      await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)),
      isTrue,
    );
    // Prove the watchdog is really polling before asserting that it stops.
    expect(
      await _waitFor(() => polls > 3, const Duration(seconds: 3)),
      isTrue,
      reason: 'a connected client must arm the 1 Hz backlog watchdog',
    );

    await client.close();
    expect(
      await _waitFor(() => tap.clientCount == 0, const Duration(seconds: 3)),
      isTrue,
      reason: 'EOF must remove the last client',
    );

    final idlePolls = polls;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      polls,
      idlePolls,
      reason: 'no clients means no polling timer (10x the injected interval)',
    );

    await sub.cancel();
    client.destroy();
    await tap.dispose();
  });

  test('an asynchronous peer reset is consumed and drops the client', () async {
    final uncaught = <Object>[];
    var connected = false;
    var dropped = false;
    Object? setupError;
    PcmTap? tap;

    // socket.done completes with a SocketException when the peer sends RST.
    // Before the fix that error was unhandled and became a zone-level
    // uncaught exception; the deterministic reproduction is SO_LINGER=0 on
    // the client, with data already queued to the server's send buffer so the
    // failure surfaces asynchronously instead of as a synchronous add() throw.
    await runZonedGuarded(
      () async {
        try {
          // The tap must be started inside this zone: the accepted socket's
          // async `done` error is delivered to the zone that created it, so an
          // unhandled error only becomes observable here.
          final bound = await _startTap();
          tap = bound.tap;
          final raw = await RawSocket.connect(
            InternetAddress.loopbackIPv4,
            bound.port,
          );
          // macOS: SOL_SOCKET=0xffff / SO_LINGER=0x0080.
          // Linux: SOL_SOCKET=1 / SO_LINGER=13. struct linger = {onoff, linger}.
          final linger = Uint8List(8);
          final lingerData = ByteData.view(linger.buffer);
          lingerData.setInt32(0, 1, Endian.host);
          lingerData.setInt32(4, 0, Endian.host);
          raw.setRawOption(
            RawSocketOption(
              Platform.isMacOS ? 0xffff : 1,
              Platform.isMacOS ? 0x0080 : 13,
              linger,
            ),
          );

          connected = await _waitFor(
            () => tap!.clientCount == 1,
            const Duration(seconds: 3),
          );
          if (!connected) return;

          // Queue enough data that a later reset must fail an in-flight write
          // on the socket's async done path. The client never reads.
          tap!.write(Uint8List(1024 * 1024));
          await Future<void>.delayed(const Duration(milliseconds: 50));

          await raw.close(); // SO_LINGER=0 turns this close into a TCP RST.
          dropped = await _waitFor(
            () => tap!.clientCount == 0,
            const Duration(seconds: 3),
          );
        } catch (error) {
          // A setup failure (e.g. the allocated port was stolen before PcmTap
          // bound it) must fail the test as a setup error, not be counted as
          // the uncaught socket.done error this test is about.
          setupError = error;
        } finally {
          await tap?.dispose();
        }
      },
      (error, stack) {
        uncaught.add(error);
      },
    );

    expect(setupError, isNull, reason: 'test setup failed: $setupError');
    expect(connected, isTrue, reason: 'the loopback client connected');
    expect(
      uncaught,
      isEmpty,
      reason:
          'the socket.done SocketException must be handled inside PcmTap, '
          'not escape as an uncaught asynchronous error',
    );
    expect(
      dropped,
      isTrue,
      reason: 'a reset peer must be removed from the broadcast set',
    );
    expect(tap!.clientCount, 0);
  }, timeout: const Timeout(Duration(seconds: 15)));
}

/// Allocates a loopback TCP port chosen by the OS: bind to port 0, read the
/// assigned port, then release it so [PcmTap] can bind it.
///
/// 17890 is outside the ephemeral range on macOS and Linux, and [_startTap]
/// skips it explicitly, so a test can no longer collide with a running
/// app/bridge or with a leftover process holding a hardcoded test port.
Future<int> _allocatePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

/// Starts a [PcmTap] on a freshly allocated port and returns it together with
/// the port to connect to.
///
/// [build] overrides the constructor so a test can inject a probe interval,
/// log sink or backlog reader; it runs on every allocation attempt.
///
/// [PcmTap.start] does not throw on a bind failure (it records the error, enters
/// the failed state and retries on its own), so the way to notice here that
/// another process took the port between [_allocatePort] and the bind is the
/// `enabled` flag. Retrying a few times closes that window without ever
/// falling back to a fixed port; a failed attempt is disposed first so its
/// retry timer cannot outlive the test.
Future<_BoundTap> _startTap({PcmTap Function(int port)? build}) async {
  Object? lastFailure;
  for (var attempt = 0; attempt < 5; attempt++) {
    final port = await _allocatePort();
    if (port == PcmTap.defaultPort) continue;
    final tap = build == null ? PcmTap(port: port) : build(port);
    await tap.start();
    if (tap.enabled) return _BoundTap(tap, port);
    lastFailure = 'bind failed on allocated port $port';
    await tap.dispose();
  }
  fail('could not start PcmTap on an OS-allocated port: $lastFailure');
}

class _BoundTap {
  const _BoundTap(this.tap, this.port);

  final PcmTap tap;
  final int port;
}

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}
