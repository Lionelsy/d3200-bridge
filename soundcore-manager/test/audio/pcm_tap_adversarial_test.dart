// Adversarial shutdown and concurrency cases for [PcmTap].
//
// The documented shutdown cases live in the main PcmTap suites. This file
// attacks the races around `dispose()`: connections attempting to join the
// server while the listener is being torn down (they must be released and must
// not re-arm the backlog watchdog), a zero close-grace boundary with a wedged
// peer, and a producer that keeps calling `write()` while shutdown runs (no
// synchronous throw or uncaught zone error may escape).
//
// Ports are always OS-allocated (`port: 0` via a probe bind), never the
// production port.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'connections racing dispose are all released and leave no backlog timer',
    () async {
      const probe = Duration(milliseconds: 25);
      const grace = Duration(milliseconds: 120);
      final periodicTimers = <Timer>[];
      final allClients = <RawSocket>[];
      addTearDown(() async {
        for (final raw in allClients) {
          try {
            await raw.close().timeout(const Duration(seconds: 1));
          } catch (_) {
            // Already gone.
          }
        }
      });

      await runZoned(() async {
        for (var round = 0; round < 4; round++) {
          final tap = await _startTap(
            (port) => PcmTap(
              port: port,
              slowClientProbeInterval: probe,
              closeGracePeriod: grace,
              logSink: (_) {},
            ),
          );
          addTearDown(() async {
            try {
              await tap.dispose().timeout(const Duration(seconds: 2));
            } catch (_) {}
          });
          expect(
            periodicTimers.where((timer) => timer.isActive),
            isEmpty,
            reason: 'a fresh tap has no watchdog before any client',
          );

          // One accepted client ensures shutdown has a real client set.
          final early = await RawSocket.connect(
            InternetAddress.loopbackIPv4,
            tap.port,
          );
          allClients.add(early);
          expect(
            await _waitFor(
              () => tap.clientCount >= 1,
              const Duration(seconds: 2),
            ),
            isTrue,
            reason: 'the initial client was accepted',
          );
          expect(
            periodicTimers.where((timer) => timer.isActive),
            isNotEmpty,
            reason: 'the accepted client armed the backlog watchdog',
          );

          // Several more connect attempts race the shutdown itself.
          final racing = <Future<RawSocket?>>[
            for (var i = 0; i < 4; i++) _tryConnect(tap.port),
          ];
          if (round.isOdd) {
            await Future<void>.delayed(Duration.zero);
          }

          final stopwatch = Stopwatch()..start();
          await tap.dispose().timeout(const Duration(seconds: 2));
          stopwatch.stop();
          expect(
            stopwatch.elapsed,
            lessThan(const Duration(seconds: 1)),
            reason: 'dispose stays bounded while accepts race it',
          );
          expect(tap.enabled, isFalse);
          expect(tap.clientCount, 0);

          final results = await Future.wait(racing)
              .timeout(const Duration(seconds: 3));
          for (final raw in results.whereType<RawSocket>()) {
            allClients.add(raw);
            expect(
              await _drainRawUntilClosed(raw, const Duration(seconds: 2)),
              isTrue,
              reason:
                  'every racing connection that was accepted must '
                  'observe the close',
            );
          }

          // Let any accept callback already queued run before checking the
          // set and the watchdog again.
          await Future<void>.delayed(const Duration(milliseconds: 30));
          expect(
            tap.clientCount,
            0,
            reason: 'a late accept must not join the client set',
          );
          expect(tap.enabled, isFalse);
          expect(
            periodicTimers.where((timer) => timer.isActive),
            isEmpty,
            reason: 'a late accept must not re-arm the watchdog after dispose',
          );
        }
      }, zoneSpecification: _capturePeriodicTimers(periodicTimers, probe));
    },
    timeout: const Timeout(Duration(seconds: 25)),
  );

  test(
    'a zero close grace period still destroys a wedged peer promptly',
    () async {
      final tap = await _startTap(
        (port) => PcmTap(
          port: port,
          closeGracePeriod: Duration.zero,
          // Keep the slow-client watchdog from evicting the wedged peer
          // before dispose is reached.
          slowClientProbeInterval: const Duration(seconds: 1),
          logSink: (_) {},
        ),
      );
      final stuck = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        tap.port,
      );
      addTearDown(() async {
        try {
          await stuck.close().timeout(const Duration(seconds: 1));
        } catch (_) {}
        try {
          await tap.dispose().timeout(const Duration(seconds: 2));
        } catch (_) {}
      });

      expect(
        await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 2)),
        isTrue,
        reason: 'the non-reading peer was accepted',
      );
      for (var i = 0; i < 16; i++) {
        tap.write(Uint8List(1024 * 1024));
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(
        tap.clientCount,
        1,
        reason: 'the non-reading peer is still wedged when dispose starts',
      );

      final stopwatch = Stopwatch()..start();
      await tap.dispose().timeout(const Duration(seconds: 2));
      stopwatch.stop();

      expect(
        stopwatch.elapsed,
        lessThan(const Duration(seconds: 1)),
        reason: 'a zero grace period must fall back to destroy immediately',
      );
      expect(tap.enabled, isFalse);
      expect(tap.clientCount, 0);
      expect(
        await _drainRawUntilClosed(stuck, const Duration(seconds: 2)),
        isTrue,
        reason: 'the wedged client observes the forced close',
      );
    },
    timeout: const Timeout(Duration(seconds: 20)),
  );

  test('writes racing dispose never throw to the caller or escape as uncaught '
      'errors', () async {
    final uncaught = <Object>[];
    Object? setupError;
    Object? writeError;
    PcmTap? tap;
    Socket? client;
    StreamSubscription<Uint8List>? clientSub;
    var observedDone = false;
    var received = 0;
    var elapsed = const Duration(seconds: 10);
    var disposedEnabled = true;
    var disposedClients = -1;

    await runZonedGuarded(
      () async {
        var writing = true;
        Future<void>? writerFuture;
        try {
          final started = await _startTap(
            (port) => PcmTap(
              port: port,
              slowClientProbeInterval: const Duration(milliseconds: 25),
              closeGracePeriod: const Duration(milliseconds: 250),
              logSink: (_) {},
            ),
          );
          tap = started;
          final socket = await Socket.connect(
            InternetAddress.loopbackIPv4,
            started.port,
          );
          client = socket;
          clientSub = socket.listen(
            (chunk) => received += chunk.length,
            onDone: () => observedDone = true,
            onError: (Object _) => observedDone = true,
          );
          if (!await _waitFor(
            () => started.clientCount == 1,
            const Duration(seconds: 2),
          )) {
            setupError = StateError('the loopback client was not accepted');
            return;
          }

          writerFuture = () async {
            var i = 0;
            while (writing) {
              try {
                started.write(
                  Uint8List.fromList(List<int>.filled(2048, i & 0xFF)),
                );
                i++;
              } catch (error) {
                writeError = error;
                break;
              }
              await Future<void>.delayed(const Duration(milliseconds: 1));
            }
          }();
          await Future<void>.delayed(const Duration(milliseconds: 15));

          final stopwatch = Stopwatch()..start();
          await started.dispose().timeout(const Duration(seconds: 3));
          stopwatch.stop();
          elapsed = stopwatch.elapsed;
          disposedEnabled = started.enabled;
          disposedClients = started.clientCount;
        } catch (error) {
          setupError = error;
        } finally {
          writing = false;
          if (writerFuture != null) {
            try {
              await writerFuture.timeout(const Duration(seconds: 1));
            } catch (error) {
              setupError ??= error;
            }
          }
          await _waitFor(() => observedDone, const Duration(seconds: 2));
        }
      },
      (error, stackTrace) {
        uncaught.add(error);
      },
    );

    await clientSub?.cancel();
    client?.destroy();
    if (tap != null) {
      try {
        await tap!.dispose().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }

    expect(setupError, isNull, reason: 'setup failed: $setupError');
    expect(writeError, isNull, reason: 'write() must not throw to its caller');
    expect(
      uncaught,
      isEmpty,
      reason: 'a write racing shutdown must not produce an uncaught error',
    );
    expect(
      elapsed,
      lessThan(const Duration(seconds: 1)),
      reason: 'a healthy client closes promptly during writes',
    );
    expect(disposedEnabled, isFalse);
    expect(disposedClients, 0);
    expect(
      observedDone,
      isTrue,
      reason: 'the healthy client observes end-of-stream',
    );
    expect(received, greaterThan(0));
  }, timeout: const Timeout(Duration(seconds: 20)));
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
/// failures, so `enabled` is the only way to notice that another process took
/// the port between allocation and bind.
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

/// Attempts a raw client connection, reporting failure or timeout as null so a
/// racing connection never fails the test harness itself.
Future<RawSocket?> _tryConnect(int port) async {
  try {
    return await RawSocket.connect(
      InternetAddress.loopbackIPv4,
      port,
    ).timeout(const Duration(seconds: 1));
  } catch (_) {
    return null;
  }
}

/// Drains a raw client until the peer closes it, discarding buffered audio.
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
  final observed = await closed.future.timeout(timeout, onTimeout: () => false);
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

/// Captures periodic timers created with [interval] so a test can assert the
/// backlog watchdog is not left armed after shutdown.
ZoneSpecification _capturePeriodicTimers(List<Timer> sink, Duration interval) {
  return ZoneSpecification(
    createPeriodicTimer: (self, parent, zone, duration, callback) {
      final timer = parent.createPeriodicTimer(zone, duration, callback);
      if (duration == interval) sink.add(timer);
      return timer;
    },
  );
}
