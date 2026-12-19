// Behavior hardening for PcmTap: EOF reclamation after discarding client
// bytes, single-to-double client broadcast byte equality, and the real
// SO_NWRITE observation path with a non-reading peer under log-only mode.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:flutter_test/flutter_test.dart';

Future<int> _allocatePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

class _BoundTap {
  const _BoundTap(this.tap, this.port);

  final PcmTap tap;
  final int port;
}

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

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  test('client bytes are discarded and EOF still reclaims the client', () async {
    final bound = await _startTap();
    final tap = bound.tap;
    addTearDown(() async {
      await tap.dispose();
    });

    final first = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final firstReceived = BytesBuilder(copy: false);
    final firstSub = first.listen(firstReceived.add);
    addTearDown(() async {
      await firstSub.cancel();
      first.destroy();
    });
    expect(await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)), isTrue);

    // Send data into the tap (it only writes, so it must drain and discard),
    // then half-close the write side.
    first.add(List<int>.filled(256, 0x41));
    await first.flush();
    await first.close();
    expect(
      await _waitFor(() => tap.clientCount == 0, const Duration(seconds: 3)),
      isTrue,
      reason: 'EOF after discarded bytes must still reclaim the client',
    );
    expect(firstReceived.length, 0, reason: 'client data is never echoed');

    final fresh = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final freshReceived = BytesBuilder(copy: false);
    final freshSub = fresh.listen(freshReceived.add);
    addTearDown(() async {
      await freshSub.cancel();
      fresh.destroy();
    });
    expect(await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)), isTrue);

    final frame = Uint8List.fromList(
      List<int>.generate(640, (i) => i % 251),
    );
    tap.write(frame);
    expect(
      await _waitFor(
        () => freshReceived.length == frame.length,
        const Duration(seconds: 3),
      ),
      isTrue,
      reason: 'fresh client still receives PCM after reclamation',
    );
    expect(freshReceived.takeBytes(), frame);
  });

  test('single client receives every frame and a second client joins the same broadcast byte for byte', () async {
    final bound = await _startTap();
    final tap = bound.tap;
    addTearDown(() async {
      await tap.dispose();
    });

    final first = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final firstReceived = BytesBuilder(copy: false);
    final firstSub = first.listen(firstReceived.add);
    addTearDown(() async {
      await firstSub.cancel();
      first.destroy();
    });
    expect(await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)), isTrue);

    final firstFrames = <Uint8List>[
      for (var i = 0; i < 4; i++)
        Uint8List.fromList(
          List<int>.generate(320, (j) => (i * 37 + j) % 256),
        ),
    ];
    final expectedFirst = <int>[];
    for (final frame in firstFrames) {
      expectedFirst.addAll(frame);
      tap.write(frame);
    }
    expect(
      await _waitFor(
        () => firstReceived.length == expectedFirst.length,
        const Duration(seconds: 3),
      ),
      isTrue,
      reason: 'single client receives all frames',
    );
    expect(tap.clientCount, 1);

    final second = await Socket.connect(
      InternetAddress.loopbackIPv4,
      bound.port,
    );
    final secondReceived = BytesBuilder(copy: false);
    final secondSub = second.listen(secondReceived.add);
    addTearDown(() async {
      await secondSub.cancel();
      second.destroy();
    });
    expect(await _waitFor(() => tap.clientCount == 2, const Duration(seconds: 3)), isTrue);

    final secondFrames = <Uint8List>[
      for (var i = 0; i < 5; i++)
        Uint8List.fromList(
          List<int>.generate(320, (j) => (i * 53 + j + 7) % 256),
        ),
    ];
    final expectedSecond = <int>[];
    for (final frame in secondFrames) {
      expectedSecond.addAll(frame);
      tap.write(frame);
    }
    final totalFirst = expectedFirst.length + expectedSecond.length;
    expect(
      await _waitFor(
        () =>
            firstReceived.length == totalFirst &&
            secondReceived.length == expectedSecond.length,
        const Duration(seconds: 3),
      ),
      isTrue,
      reason: 'both clients receive the whole second broadcast',
    );
    final firstBytes = firstReceived.takeBytes();
    final secondBytes = secondReceived.takeBytes();
    expect(firstBytes.sublist(0, expectedFirst.length), expectedFirst);
    expect(firstBytes.sublist(expectedFirst.length), expectedSecond);
    expect(secondBytes, expectedSecond);
    expect(
      firstBytes.sublist(expectedFirst.length),
      secondBytes,
      reason: 'both clients receive the same broadcast bytes in order',
    );
    expect(tap.clientCount, 2);
  });

  test(
    'log-only mode observes real SO_NWRITE high water for a non-reading peer and keeps both clients',
    () async {
      final logs = <String>[];
      final bound = await _startTap(
        build: (port) => PcmTap(
          port: port,
          slowClientLogOnly: true,
          slowClientProbeInterval: const Duration(milliseconds: 10),
          logSink: logs.add,
        ),
      );
      final tap = bound.tap;
      Socket? healthy;
      StreamSubscription<Uint8List>? healthySub;
      RawSocket? stuck;
      var healthyBytes = 0;
      addTearDown(() async {
        try {
          await healthySub?.cancel();
        } catch (_) {}
        try {
          healthy?.destroy();
        } catch (_) {}
        try {
          await tap.dispose();
        } catch (_) {}
        try {
          await stuck?.close().timeout(const Duration(seconds: 2));
        } catch (_) {}
      });

      healthy = await Socket.connect(
        InternetAddress.loopbackIPv4,
        bound.port,
      );
      healthySub = healthy.listen((chunk) {
        healthyBytes += chunk.length;
      });
      // A raw peer that never listens or reads: its kernel send buffer stays
      // pinned once filled.
      stuck = await RawSocket.connect(
        InternetAddress.loopbackIPv4,
        bound.port,
      );
      expect(await _waitFor(() => tap.clientCount == 2, const Duration(seconds: 3)), isTrue);

      final payload = Uint8List(1024 * 1024)..fillRange(0, 1024 * 1024, 0x5a);
      for (var i = 0; i < 16; i++) {
        tap.write(payload);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        if (logs.any((line) => line.contains('log-only: would evict slow client'))) {
          break;
        }
      }
      final sawWouldEvict = await _waitFor(
        () => logs.any(
          (line) => line.contains('log-only: would evict slow client'),
        ),
        const Duration(seconds: 5),
      );
      expect(
        sawWouldEvict,
        isTrue,
        reason: 'real SO_NWRITE polling should reach the high water; logs: '
            '${logs.join(' | ')}',
      );
      final detected = logs.firstWhere(
        (line) => line.contains('slow client backlog detected'),
      );
      final pendingMatch = RegExp(r'pending=(\d+)B').firstMatch(detected);
      expect(pendingMatch, isNotNull);
      expect(
        int.parse(pendingMatch!.group(1)!),
        greaterThanOrEqualTo(PcmTap.slowClientHighWaterMarkBytes),
      );
      final wouldEvict = logs.firstWhere(
        (line) => line.contains('log-only: would evict slow client'),
      );
      expect(wouldEvict, contains('strikes=10'));
      expect(
        tap.clientCount,
        2,
        reason: 'log-only never evicts, even after the would-evict sample',
      );
      expect(healthyBytes, greaterThan(0));
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
