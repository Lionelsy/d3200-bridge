// PcmTap shutdown against peers that do not cooperate.
//
// A tap client is the bridge helper; during app shutdown it may be wedged (not
// reading, kernel send buffer pinned). `dispose()` must therefore finish in a
// bounded time: close gracefully while the peer drains, and destroy the
// connection once a grace period expires. Every client must be released, not
// just the ones that happened to be idle.
//
// These cases use the production grace period (no injection) and OS-allocated
// ports (`port: 0` via a probe bind); the healthy peer is always drained before
// dispose so its bytes are complete before the shutdown starts. A separate file
// covers the injected long-grace drain of a healthy-only session.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'dispose is bounded with a wedged peer and already-drained healthy peer',
    () async {
      final tap = await _startTap();
      final clients = _ClientGraveyard();
      addTearDown(() => clients.dispose(tap));

      final healthy = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(healthy);
      var healthyReceived = 0;
      healthy.listen((chunk) => healthyReceived += chunk.length);

      // A peer that never reads: its receive window closes and the tap's send
      // path piles up behind it.
      final stuck = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(stuck);

      expect(
        await _waitFor(
          () => tap.clientCount == 2,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'both loopback clients were accepted',
      );

      // 16 MB total: far beyond one kernel send buffer, so the wedged peer can
      // never drain on its own. The healthy peer must receive every byte while
      // the tap is still running.
      const chunkSize = 1024 * 1024;
      const chunks = 16;
      for (var i = 0; i < chunks; i++) {
        tap.write(Uint8List(chunkSize));
      }
      expect(
        await _waitFor(
          () => healthyReceived == chunkSize * chunks,
          const Duration(seconds: 10),
        ),
        isTrue,
        reason: 'the healthy peer drains all 16 MB before the shutdown',
      );

      expect(
        tap.clientCount,
        2,
        reason: 'both peers are still connected when the shutdown starts',
      );
      final stopwatch = Stopwatch()..start();
      await tap.dispose().timeout(const Duration(seconds: 4));
      stopwatch.stop();

      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: 'the wedged peer is destroyed at the grace-period bound instead '
            'of blocking the shutdown',
      );
      expect(tap.enabled, isFalse);
      expect(tap.clientCount, 0);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'two concurrent disposes both complete against a wedged peer',
    () async {
      final tap = await _startTap();
      final clients = _ClientGraveyard();
      addTearDown(() => clients.dispose(tap));

      final stuck = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(stuck);
      expect(
        await _waitFor(
          () => tap.clientCount == 1,
          const Duration(seconds: 3),
        ),
        isTrue,
      );
      // Far more than a loopback receive buffer can absorb: the peer's window
      // closes and the tap's queue cannot drain.
      for (var i = 0; i < 16; i++) {
        tap.write(Uint8List(1024 * 1024));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(tap.clientCount, 1, reason: 'the wedged peer is still connected');

      final stopwatch = Stopwatch()..start();
      await Future.wait([
        tap.dispose(),
        tap.dispose(),
      ]).timeout(const Duration(seconds: 4));
      stopwatch.stop();

      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 2)),
        reason: 'a second dispose must not wait for the first grace period again',
      );
      expect(tap.enabled, isFalse);
      expect(tap.clientCount, 0);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'every client is released, including the wedged one',
    () async {
      final tap = await _startTap();
      final clients = _ClientGraveyard();
      addTearDown(() => clients.dispose(tap));

      var earlyDone = false;
      final early = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(early);
      early.listen(
        (_) {},
        onDone: () => earlyDone = true,
        onError: (Object _) => earlyDone = true,
      );
      expect(
        await _waitFor(
          () => tap.clientCount == 1,
          const Duration(seconds: 3),
        ),
        isTrue,
      );

      // The wedged peer joins second and never reads.
      final stuck = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(stuck);

      var racingDone = false;
      final racing = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(racing);
      racing.listen(
        (_) {},
        onDone: () => racingDone = true,
        onError: (Object _) => racingDone = true,
      );

      expect(
        await _waitFor(
          () => tap.clientCount == 3,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'early, wedged and racing clients are all in the broadcast set',
      );
      // Far more than a loopback receive buffer can absorb, so the wedged
      // peer keeps its queue pinned through the whole shutdown.
      for (var i = 0; i < 16; i++) {
        tap.write(Uint8List(1024 * 1024));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        tap.clientCount,
        3,
        reason: 'all three peers are still connected before the shutdown',
      );

      await tap.dispose().timeout(const Duration(seconds: 4));

      expect(tap.clientCount, 0);
      expect(
        await _waitFor(() => earlyDone, const Duration(seconds: 3)),
        isTrue,
        reason: 'the early client observes the close',
      );
      expect(
        await _waitFor(() => racingDone, const Duration(seconds: 3)),
        isTrue,
        reason: 'the client that joined just before dispose observes the close',
      );
      expect(
        await _drainRawUntilClosed(stuck, const Duration(seconds: 3)),
        isTrue,
        reason: 'the wedged client observes read-closed after the destroy '
            'fallback, not just a server-side set removal',
      );
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  test(
    'after dispose, writes and repeated disposes are silent and no client stays',
    () async {
      final tap = await _startTap();
      final clients = _ClientGraveyard();
      addTearDown(() => clients.dispose(tap));

      final client = await Socket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      clients.add(client);
      client.listen((_) {});
      expect(
        await _waitFor(
          () => tap.clientCount == 1,
          const Duration(seconds: 3),
        ),
        isTrue,
      );

      await tap.dispose().timeout(const Duration(seconds: 3));
      expect(tap.enabled, isFalse);
      expect(tap.clientCount, 0);

      // Writes after shutdown are dropped without throwing, and a second
      // dispose returns promptly.
      tap.write(Uint8List(640));
      tap.write(Uint8List(0));
      await tap.dispose().timeout(const Duration(seconds: 3));

      // A connection attempt after the listener is gone is either refused or
      // accepted and immediately destroyed; it must never join the set.
      var refused = false;
      var connected = false;
      try {
        final late = await Socket.connect(
          InternetAddress.loopbackIPv4,
          tap.port,
          timeout: const Duration(seconds: 1),
        );
        clients.add(late);
        connected = true;
        late.destroy();
      } on SocketException {
        refused = true;
      }
      expect(refused || connected, isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(tap.clientCount, 0);
      expect(tap.enabled, isFalse);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}

/// Tracks every client a case opens so a failing assertion cannot leave a
/// wedged socket parked on the tap's close path.
class _ClientGraveyard {
  final List<Object> _clients = <Object>[];

  void add(Object client) => _clients.add(client);

  Future<void> dispose(PcmTap tap) async {
    for (final client in _clients) {
      try {
        if (client is Socket) {
          client.destroy();
        } else if (client is RawSocket) {
          // Closing the client unblocks a server-side close still waiting on
          // this peer; awaiting is bounded so teardown can never hang.
          await client.close().timeout(const Duration(seconds: 3));
        }
      } catch (_) {
        // The connection may already be gone; nothing to release.
      }
    }
    try {
      await tap.dispose().timeout(const Duration(seconds: 3));
    } catch (_) {
      // A wedged peer may have outlived the test body; the socket destroys
      // above already released it.
    }
  }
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

/// Starts a [PcmTap] on an OS-allocated port. [PcmTap.start] swallows bind
/// failures, so an `enabled` check is the only way to notice that another
/// process took the port between allocation and bind.
Future<PcmTap> _startTap({PcmTap Function(int port)? build}) async {
  Object? lastFailure;
  for (var attempt = 0; attempt < 5; attempt++) {
    final port = await _allocatePort();
    if (port == PcmTap.defaultPort) continue;
    final tap = build == null ? PcmTap(port: port) : build(port);
    await tap.start();
    if (tap.enabled) return tap;
    lastFailure = 'bind failed on allocated port $port';
    await tap.dispose();
  }
  fail('could not start PcmTap on an OS-allocated port: $lastFailure');
}

/// Drains a raw client until the peer closes it, discarding buffered audio.
///
/// A [RawSocket] that is not listened to never observes EOF; enabling the read
/// events after the server closed the connection is what proves the peer was
/// actually released instead of merely removed from a set.
Future<bool> _drainRawUntilClosed(RawSocket raw, Duration timeout) async {
  final closed = Completer<bool>();

  void finish() {
    if (!closed.isCompleted) closed.complete(true);
  }

  final subscription = raw.listen(
    (event) {
      if (event == RawSocketEvent.read) {
        while (raw.read() != null) {
          // Discard buffered audio; the assertion is about the close.
        }
      } else if (event == RawSocketEvent.readClosed ||
          event == RawSocketEvent.closed) {
        finish();
      }
    },
    onDone: finish,
    onError: (Object _) => finish(),
  );
  final observed = await closed.future.timeout(
    timeout,
    onTimeout: () => false,
  );
  await subscription.cancel();
  return observed;
}

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}
