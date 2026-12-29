// Listener-state regressions for the app's PCM tap: the state machine
// (idle, binding, listening, skipped, failed), the bounded retry schedule,
// late binds after dispose, client cleanup on dispose and the static
// default-port slot consulted by in-app clients.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('listener state machine', () {
    test('start moves the listener from idle to binding to listening', () {
      final printed = _captureDebugPrint();
      fakeAsync((async) {
        final logs = <String>[];
        final tap = PcmTap(port: 0, logSink: logs.add);
        expect(tap.state.value, PcmTapState.idle);
        expect(tap.enabled, isFalse);

        final gate = Completer<ServerSocket>();
        final server = _FakeServerSocket();
        final bindAddresses = <Object?>[];
        final bindPorts = <int>[];
        final bindShared = <Object?>[];
        var startDone = false;

        IOOverrides.runZoned(
          () => unawaited(tap.start().then((_) => startDone = true)),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                bindAddresses.add(address);
                bindPorts.add(port);
                bindShared.add(shared);
                return gate.future;
              },
        );

        // The state is binding while attempt 1 is still in flight and
        // start() has not returned yet.
        expect(tap.state.value, PcmTapState.binding);
        expect(tap.enabled, isFalse);
        expect(startDone, isFalse);
        expect(bindAddresses, hasLength(1));
        expect(bindAddresses.single, InternetAddress.loopbackIPv4);
        expect(bindPorts.single, 0);
        expect(bindShared.single, isFalse);

        gate.complete(server);
        async.flushMicrotasks();
        expect(startDone, isTrue, reason: 'start() returns after attempt 1');
        expect(tap.state.value, PcmTapState.listening);
        expect(tap.enabled, isTrue);
        expect(tap.lastError, isNull);
        expect(server.listenCalls, 1);
        expect(logs, isEmpty, reason: 'a first-attempt success logs nothing');
        expect(printed.where((line) => line.contains('[PcmTap]')).toList(), [
          '[PcmTap] listening on 127.0.0.1:0',
        ]);
        expect(async.pendingTimers, isEmpty);

        unawaited(tap.dispose());
        async.flushMicrotasks();
        expect(tap.state.value, PcmTapState.idle);
        expect(server.closeCalls, 1);
      });
    });

    test('a bind failure sets failed, records lastError, logs once and arms one retry timer', () {
      fakeAsync((async) {
        const error = SocketException('simulated address in use');
        final logs = <String>[];
        var binds = 0;
        final tap = PcmTap(port: 0, logSink: logs.add);
        var startDone = false;

        IOOverrides.runZoned(
          () => unawaited(tap.start().then((_) => startDone = true)),
          serverSocketBind:
              (
                address,
                port, {
                backlog = 0,
                v6Only = false,
                shared = false,
              }) async {
                binds++;
                throw error;
              },
        );
        async.flushMicrotasks();

        expect(binds, 1);
        expect(startDone, isTrue, reason: 'start() returns after attempt 1');
        expect(tap.state.value, PcmTapState.failed);
        expect(tap.enabled, isFalse);
        expect(tap.lastError, same(error));
        expect(logs, ['[PcmTap] bind failed on 0: $error']);
        expect(async.pendingTimers, hasLength(1));
        expect(
          async.pendingTimers.single.duration,
          const Duration(milliseconds: 500),
        );

        // The retry timer fires at 500 ms with exactly one more attempt.
        async.elapse(const Duration(milliseconds: 499));
        expect(binds, 1);
        async.elapse(const Duration(milliseconds: 1));
        expect(binds, 2);

        unawaited(tap.dispose());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('retryDelayFor returns the bounded backoff schedule', () {
      expect(PcmTap.retryBaseDelay, const Duration(milliseconds: 500));
      expect(PcmTap.retryMaxDelay, const Duration(seconds: 5));

      final expected = <int, Duration>{
        1: const Duration(milliseconds: 500),
        2: const Duration(seconds: 1),
        3: const Duration(seconds: 2),
        4: const Duration(seconds: 4),
        5: const Duration(seconds: 5),
        6: const Duration(seconds: 5),
        100: const Duration(seconds: 5),
      };
      for (final entry in expected.entries) {
        expect(
          PcmTap.retryDelayFor(entry.key),
          entry.value,
          reason: 'failure count ${entry.key}',
        );
      }
      // Counts below one are treated as the first failure.
      expect(PcmTap.retryDelayFor(0), PcmTap.retryDelayFor(1));
      expect(PcmTap.retryDelayFor(-7), PcmTap.retryDelayFor(1));
    });

    test('bind failure logging samples attempts 1, 2, 3, 12 and 24 and stays silent otherwise', () {
      fakeAsync((async) {
        const error = SocketException('address in use');
        final logs = <String>[];
        final loggedAtAttempt = <int>[];
        var attempts = 0;
        final tap = PcmTap(
          port: 0,
          logSink: (line) {
            logs.add(line);
            loggedAtAttempt.add(attempts);
          },
        );

        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (
                address,
                port, {
                backlog = 0,
                v6Only = false,
                shared = false,
              }) async {
                attempts++;
                throw error;
              },
        );
        async.flushMicrotasks();
        expect(attempts, 1);
        expect(logs, ['[PcmTap] bind failed on 0: $error']);
        expect(loggedAtAttempt, [1]);
        expect(async.pendingTimers, hasLength(1));
        expect(async.pendingTimers.single.duration, PcmTap.retryDelayFor(1));

        for (var failure = 1; failure < 24; failure++) {
          async.elapse(PcmTap.retryDelayFor(failure));
          expect(attempts, failure + 1);
          expect(async.pendingTimers, hasLength(1));
          expect(
            async.pendingTimers.single.duration,
            PcmTap.retryDelayFor(failure + 1),
            reason: 'after failure ${failure + 1}',
          );
        }
        expect(logs, hasLength(5));
        expect(loggedAtAttempt, [1, 2, 3, 12, 24]);
        expect(
          logs.every((line) => line == '[PcmTap] bind failed on 0: $error'),
          isTrue,
          reason: 'no scheduling or state line reaches the log sink',
        );

        // Failure 25 is silent as well.
        async.elapse(PcmTap.retryDelayFor(24));
        expect(attempts, 25);
        expect(logs, hasLength(5));
        expect(loggedAtAttempt, [1, 2, 3, 12, 24]);

        unawaited(tap.dispose());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
        expect(tap.state.value, PcmTapState.idle);
      });
    });

    test(
      'retry attempts keep the failed state and recovery is logged once',
      () {
        fakeAsync((async) {
          const firstError = SocketException('first failure');
          const secondError = SocketException('second failure');
          final logs = <String>[];
          final states = <PcmTapState>[];
          final gates = <Completer<ServerSocket>>[];
          final server = _FakeServerSocket();
          final tap = PcmTap(port: 0, logSink: logs.add);

          IOOverrides.runZoned(
            () => unawaited(tap.start()),
            serverSocketBind:
                (address, port, {backlog = 0, v6Only = false, shared = false}) {
                  final gate = Completer<ServerSocket>();
                  gates.add(gate);
                  return gate.future;
                },
          );
          states.add(tap.state.value);
          expect(tap.state.value, PcmTapState.binding);
          expect(tap.enabled, isFalse);
          expect(gates, hasLength(1));

          gates[0].completeError(firstError);
          async.flushMicrotasks();
          states.add(tap.state.value);
          expect(tap.state.value, PcmTapState.failed);
          expect(tap.lastError, same(firstError));
          expect(logs, ['[PcmTap] bind failed on 0: $firstError']);
          expect(async.pendingTimers.single.duration, PcmTap.retryDelayFor(1));

          // The retry attempt in flight keeps the failed state; it never
          // re-enters binding.
          async.elapse(PcmTap.retryDelayFor(1));
          expect(gates, hasLength(2));
          states.add(tap.state.value);
          expect(tap.state.value, PcmTapState.failed);

          gates[1].completeError(secondError);
          async.flushMicrotasks();
          expect(tap.state.value, PcmTapState.failed);
          expect(tap.lastError, same(secondError));
          expect(logs, [
            '[PcmTap] bind failed on 0: $firstError',
            '[PcmTap] bind failed on 0: $secondError',
          ]);
          expect(async.pendingTimers.single.duration, PcmTap.retryDelayFor(2));

          async.elapse(PcmTap.retryDelayFor(2));
          expect(gates, hasLength(3));
          expect(tap.state.value, PcmTapState.failed);

          gates[2].complete(server);
          async.flushMicrotasks();
          states.add(tap.state.value);
          expect(states, [
            PcmTapState.binding,
            PcmTapState.failed,
            PcmTapState.failed,
            PcmTapState.listening,
          ]);

          expect(tap.state.value, PcmTapState.listening);
          expect(tap.enabled, isTrue);
          expect(tap.lastError, isNull);
          expect(server.listenCalls, 1);
          expect(logs, [
            '[PcmTap] bind failed on 0: $firstError',
            '[PcmTap] bind failed on 0: $secondError',
            '[PcmTap] bind recovered on 0 after 2 failed attempts',
          ]);
          expect(async.pendingTimers, isEmpty);

          // Recovery arms nothing further and logs nothing further.
          async.elapse(const Duration(seconds: 30));
          expect(gates, hasLength(3));
          expect(logs, hasLength(3));

          unawaited(tap.dispose());
          async.flushMicrotasks();
          expect(tap.state.value, PcmTapState.idle);
        });
      },
    );

    test('a bind that completes after dispose is closed without listening', () {
      final printed = _captureDebugPrint();
      fakeAsync((async) {
        final logs = <String>[];
        final tap = PcmTap(port: 0, logSink: logs.add);
        final gate = Completer<ServerSocket>();
        final server = _FakeServerSocket();
        var binds = 0;
        var notifications = 0;
        tap.state.addListener(() => notifications++);

        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                binds++;
                return gate.future;
              },
        );
        expect(tap.state.value, PcmTapState.binding);
        expect(binds, 1);
        expect(notifications, 1);

        var disposeDone = false;
        unawaited(tap.dispose().then((_) => disposeDone = true));
        // dispose() sets idle synchronously and never waits for the bind.
        expect(tap.state.value, PcmTapState.idle);
        expect(notifications, 2);
        async.flushMicrotasks();
        expect(disposeDone, isTrue);
        expect(gate.isCompleted, isFalse);
        expect(binds, 1);

        gate.complete(server);
        async.flushMicrotasks();

        expect(server.closeCalls, 1);
        expect(server.closed, isTrue);
        expect(server.listenCalls, 0);
        expect(tap.enabled, isFalse);
        expect(tap.state.value, PcmTapState.idle);
        expect(tap.lastError, isNull);
        expect(notifications, 2, reason: 'a late bind publishes nothing');
        expect(logs, isEmpty);
        expect(printed.where((line) => line.contains('[PcmTap]')), isEmpty);

        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 6));
        expect(binds, 1);
        expect(async.pendingTimers, isEmpty);
        expect(logs, isEmpty);
      });
    });

    test('a bind failure after dispose stays silent', () {
      final printed = _captureDebugPrint();
      fakeAsync((async) {
        final logs = <String>[];
        final tap = PcmTap(port: 0, logSink: logs.add);
        final gate = Completer<ServerSocket>();
        var binds = 0;
        var startDone = false;

        IOOverrides.runZoned(
          () => unawaited(tap.start().then((_) => startDone = true)),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                binds++;
                return gate.future;
              },
        );
        expect(tap.state.value, PcmTapState.binding);
        unawaited(tap.dispose());
        expect(tap.state.value, PcmTapState.idle);
        async.flushMicrotasks();

        gate.completeError(const SocketException('late failure'));
        async.flushMicrotasks();
        expect(startDone, isTrue);

        expect(tap.state.value, PcmTapState.idle);
        expect(tap.lastError, isNull);
        expect(tap.enabled, isFalse);
        expect(logs, isEmpty);
        expect(printed.where((line) => line.contains('[PcmTap]')), isEmpty);
        expect(async.pendingTimers, isEmpty);
        async.elapse(const Duration(seconds: 6));
        expect(binds, 1);
        expect(async.pendingTimers, isEmpty);
        expect(logs, isEmpty);
      });
    });

    test('start() after dispose is a no-op', () async {
      final logs = <String>[];
      var binds = 0;

      final neverStarted = PcmTap(port: 0, logSink: logs.add);
      await neverStarted.dispose();
      expect(neverStarted.state.value, PcmTapState.idle);
      await IOOverrides.runZoned(
        () => neverStarted.start(),
        serverSocketBind:
            (
              address,
              port, {
              backlog = 0,
              v6Only = false,
              shared = false,
            }) async {
              binds++;
              return _FakeServerSocket();
            },
      );
      expect(binds, 0);
      expect(neverStarted.state.value, PcmTapState.idle);
      expect(neverStarted.enabled, isFalse);

      final started = PcmTap(port: 0, logSink: logs.add);
      await IOOverrides.runZoned(
        () => started.start(),
        serverSocketBind:
            (
              address,
              port, {
              backlog = 0,
              v6Only = false,
              shared = false,
            }) async {
              binds++;
              return _FakeServerSocket();
            },
      );
      expect(binds, 1);
      expect(started.state.value, PcmTapState.listening);
      await started.dispose();
      expect(started.state.value, PcmTapState.idle);
      await IOOverrides.runZoned(
        () => started.start(),
        serverSocketBind:
            (
              address,
              port, {
              backlog = 0,
              v6Only = false,
              shared = false,
            }) async {
              binds++;
              return _FakeServerSocket();
            },
      );
      expect(binds, 1);
      expect(started.state.value, PcmTapState.idle);
      expect(started.enabled, isFalse);
      expect(logs, isEmpty);
    });

    test('dispose cancels a pending retry and keeps the last error', () {
      fakeAsync((async) {
        const error = SocketException('port busy');
        final logs = <String>[];
        var binds = 0;
        final tap = PcmTap(port: 0, logSink: logs.add);

        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (
                address,
                port, {
                backlog = 0,
                v6Only = false,
                shared = false,
              }) async {
                binds++;
                throw error;
              },
        );
        async.flushMicrotasks();
        expect(binds, 1);
        expect(tap.state.value, PcmTapState.failed);
        expect(async.pendingTimers.single.duration, PcmTap.retryDelayFor(1));

        unawaited(tap.dispose());
        expect(tap.state.value, PcmTapState.idle);
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
        expect(tap.lastError, same(error));
        expect(tap.enabled, isFalse);

        async.elapse(const Duration(seconds: 10));
        expect(binds, 1, reason: 'no retry fires after dispose');
        expect(logs, hasLength(1));

        // dispose() is idempotent.
        unawaited(tap.dispose());
        async.flushMicrotasks();
        expect(tap.state.value, PcmTapState.idle);
        expect(async.pendingTimers, isEmpty);
      });
    });

    test('dispose drops clients that connected before it', () async {
      final port = await _allocatePort();
      final tap = PcmTap(port: port, logSink: (_) {});
      addTearDown(tap.dispose);
      await tap.start();
      expect(tap.enabled, isTrue);
      expect(tap.state.value, PcmTapState.listening);

      final client = await Socket.connect(InternetAddress.loopbackIPv4, port);
      final received = BytesBuilder(copy: false);
      var clientDone = false;
      final subscription = client.listen(
        received.add,
        onDone: () => clientDone = true,
        onError: (Object _) => clientDone = true,
      );
      addTearDown(subscription.cancel);
      addTearDown(client.destroy);

      expect(
        await _waitFor(() => tap.clientCount == 1, const Duration(seconds: 3)),
        isTrue,
        reason: 'the loopback client connected to the tap listener',
      );
      final pcm = Uint8List.fromList(List<int>.filled(320, 7));
      tap.write(pcm);
      expect(
        await _waitFor(
          () => received.length == pcm.length,
          const Duration(seconds: 3),
        ),
        isTrue,
        reason: 'the connected client receives PCM before dispose',
      );

      await tap.dispose();
      expect(tap.enabled, isFalse);
      expect(tap.clientCount, 0);
      expect(tap.state.value, PcmTapState.idle);
      expect(
        await _waitFor(() => clientDone, const Duration(seconds: 3)),
        isTrue,
        reason: 'dispose closes the socket of an existing client',
      );
      tap.write(Uint8List.fromList(List<int>.filled(320, 9)));
      expect(
        received.length,
        pcm.length,
        reason: 'a disposed tap writes to no old client',
      );
    });

    test('the default-port tap is skipped under the test runner', () {
      expect(Platform.environment['FLUTTER_TEST'], 'true');
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
      final printed = _captureDebugPrint();

      fakeAsync((async) {
        final logs = <String>[];
        final tap = PcmTap(logSink: logs.add);
        expect(tap.port, PcmTap.defaultPort);
        expect(tap.state.value, PcmTapState.idle);

        var binds = 0;
        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (
                address,
                port, {
                backlog = 0,
                v6Only = false,
                shared = false,
              }) async {
                binds++;
                throw StateError('the default port must not bind in tests');
              },
        );
        async.flushMicrotasks();
        expect(binds, 0);
        expect(tap.state.value, PcmTapState.skipped);
        expect(tap.enabled, isFalse);
        expect(tap.clientCount, 0);
        expect(logs, isEmpty);
        expect(async.pendingTimers, isEmpty);
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
        expect(
          printed.where((line) => line.contains('[PcmTap]')).toList(),
          hasLength(1),
        );
        expect(
          printed.firstWhere((line) => line.contains('[PcmTap]')),
          contains('skipped bind on ${PcmTap.defaultPort} under FLUTTER_TEST'),
        );

        // A second start stays a no-op.
        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (
                address,
                port, {
                backlog = 0,
                v6Only = false,
                shared = false,
              }) async {
                binds++;
                throw StateError('the default port must not bind in tests');
              },
        );
        async.flushMicrotasks();
        expect(binds, 0);
        expect(tap.state.value, PcmTapState.skipped);
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
        expect(async.pendingTimers, isEmpty);
        expect(logs, isEmpty);
        expect(
          printed.where((line) => line.contains('[PcmTap]')),
          hasLength(1),
        );

        unawaited(tap.dispose());
        expect(tap.state.value, PcmTapState.idle);
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);
      });
    });

    test('a second start while already started does not bind again or arm another timer', () {
      fakeAsync((async) {
        const error = SocketException('first failure');
        final logs = <String>[];
        final gates = <Completer<ServerSocket>>[];
        final server = _FakeServerSocket();
        final tap = PcmTap(port: 0, logSink: logs.add);
        var bindCalls = 0;

        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                bindCalls++;
                final gate = Completer<ServerSocket>();
                gates.add(gate);
                return gate.future;
              },
        );
        expect(tap.state.value, PcmTapState.binding);
        expect(bindCalls, 1);

        // While binding: a second start is a no-op.
        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                bindCalls++;
                return Completer<ServerSocket>().future;
              },
        );
        async.flushMicrotasks();
        expect(bindCalls, 1);
        expect(tap.state.value, PcmTapState.binding);
        expect(async.pendingTimers, isEmpty);

        gates[0].completeError(error);
        async.flushMicrotasks();
        expect(tap.state.value, PcmTapState.failed);
        expect(async.pendingTimers, hasLength(1));
        expect(logs, hasLength(1));

        // While failed with a retry armed: a second start is a no-op.
        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                bindCalls++;
                return Completer<ServerSocket>().future;
              },
        );
        async.flushMicrotasks();
        expect(bindCalls, 1);
        expect(tap.state.value, PcmTapState.failed);
        expect(async.pendingTimers, hasLength(1));
        expect(logs, hasLength(1));

        // The armed retry runs attempt 2 and succeeds.
        async.elapse(PcmTap.retryDelayFor(1));
        expect(gates, hasLength(2));
        gates[1].complete(server);
        async.flushMicrotasks();
        expect(tap.state.value, PcmTapState.listening);
        expect(async.pendingTimers, isEmpty);
        expect(logs, hasLength(2));

        // While listening: a second start is a no-op.
        IOOverrides.runZoned(
          () => unawaited(tap.start()),
          serverSocketBind:
              (address, port, {backlog = 0, v6Only = false, shared = false}) {
                bindCalls++;
                return Completer<ServerSocket>().future;
              },
        );
        async.flushMicrotasks();
        expect(bindCalls, 2);
        expect(tap.state.value, PcmTapState.listening);
        expect(logs, hasLength(2));
        expect(async.pendingTimers, isEmpty);

        unawaited(tap.dispose());
        async.flushMicrotasks();
        expect(async.pendingTimers, isEmpty);
      });
    });
  });

  group('default-port slot and clientMayConnect', () {
    test('the default-port slot starts idle and allows connections', () {
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
      expect(PcmTap.clientMayConnect(0), isTrue);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort + 1), isTrue);
    });

    test(
      'a constructed default-port tap does not write the slot or arm a timer',
      () {
        addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
        fakeAsync((async) {
          final tap = PcmTap();
          expect(tap.state.value, PcmTapState.idle);
          expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
          expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
          expect(async.pendingTimers, isEmpty);
          unawaited(tap.dispose());
          async.flushMicrotasks();
        });
      },
    );

    test(
      'disposing a default-port tap that never started leaves the slot open',
      () async {
        addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
        final tap = PcmTap();
        await tap.dispose();
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
      },
    );

    test('starting a default-port tap owns the slot as skipped', () async {
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
      final a = PcmTap();
      addTearDown(a.dispose);
      await _startSkippedDefaultPortTap(a);
      expect(a.state.value, PcmTapState.skipped);
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
    });

    test(
      'only the current default-port owner dispose closes the slot',
      () async {
        addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
        final a = PcmTap();
        addTearDown(a.dispose);
        await _startSkippedDefaultPortTap(a);
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);

        final b = PcmTap();
        addTearDown(b.dispose);
        await _startSkippedDefaultPortTap(b);
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);

        await a.dispose();
        expect(
          PcmTap.debugDefaultPortSlotStateForTesting,
          PcmTapState.skipped,
          reason: 'a previous owner dispose is ignored',
        );
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);

        await b.dispose();
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);
      },
    );

    test(
      'a new default-port tap start reopens the slot after the owner disposed',
      () async {
        addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
        final a = PcmTap();
        addTearDown(a.dispose);
        await _startSkippedDefaultPortTap(a);
        await a.dispose();
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);

        final c = PcmTap();
        addTearDown(c.dispose);
        await _startSkippedDefaultPortTap(c);
        expect(c.state.value, PcmTapState.skipped);
        expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
        expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
      },
    );

    test('a non-default-port tap never writes the default-port slot', () async {
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);

      final first = PcmTap(port: 0, logSink: (_) {});
      await IOOverrides.runZoned(
        () => first.start(),
        serverSocketBind: (
          address,
          port, {
          backlog = 0,
          v6Only = false,
          shared = false,
        }) async => _FakeServerSocket(),
      );
      expect(first.state.value, PcmTapState.listening);
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
      await first.dispose();
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);

      final owner = PcmTap();
      addTearDown(owner.dispose);
      await _startSkippedDefaultPortTap(owner);
      final second = PcmTap(port: 0, logSink: (_) {});
      await IOOverrides.runZoned(
        () => second.start(),
        serverSocketBind: (
          address,
          port, {
          backlog = 0,
          v6Only = false,
          shared = false,
        }) async => _FakeServerSocket(),
      );
      expect(second.state.value, PcmTapState.listening);
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
      await second.dispose();
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
    });

    test('a forced failed override keeps the default port blocked across taps and a controller', () async {
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
      PcmTap.debugSetDefaultPortStateForTesting(PcmTapState.failed);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);

      final a = PcmTap();
      addTearDown(a.dispose);
      await _startSkippedDefaultPortTap(a);
      expect(a.state.value, PcmTapState.skipped);
      expect(
        PcmTap.clientMayConnect(PcmTap.defaultPort),
        isFalse,
        reason: 'the failed override wins over a skipped owner',
      );
      expect(
        PcmTap.debugDefaultPortSlotStateForTesting,
        PcmTapState.skipped,
        reason: 'the seam reports the owner-slot state only',
      );

      var binds = 0;
      final controller = IOOverrides.runZoned(
        () => RecorderController(loadPersistedState: false),
        serverSocketBind:
            (
              address,
              port, {
              backlog = 0,
              v6Only = false,
              shared = false,
            }) async {
              binds++;
              throw StateError('the default port must not bind in tests');
            },
      );
      addTearDown(controller.dispose);
      expect(binds, 0);
      expect(
        PcmTap.clientMayConnect(PcmTap.defaultPort),
        isFalse,
        reason: 'the controller tap is skipped but the override still blocks',
      );
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);

      await a.dispose();
      expect(
        PcmTap.debugDefaultPortSlotStateForTesting,
        PcmTapState.skipped,
        reason: 'the controller tap is the current owner',
      );
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);
    });

    test('the default-port override decides clientMayConnect for every listener state', () {
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
      const expected = <PcmTapState, bool>{
        PcmTapState.idle: true,
        PcmTapState.listening: true,
        PcmTapState.skipped: true,
        PcmTapState.binding: false,
        PcmTapState.failed: false,
      };
      for (final entry in expected.entries) {
        PcmTap.debugSetDefaultPortStateForTesting(entry.key);
        expect(
          PcmTap.clientMayConnect(PcmTap.defaultPort),
          entry.value,
          reason: 'override state ${entry.key.name}',
        );
        expect(
          PcmTap.clientMayConnect(0),
          isTrue,
          reason: 'non-default ports stay allowed under ${entry.key.name}',
        );
      }
    });

    test('debugResetDefaultPortStateForTesting clears the override and restores the initial slot', () async {
      addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
      PcmTap.debugSetDefaultPortStateForTesting(PcmTapState.failed);
      final owner = PcmTap();
      await _startSkippedDefaultPortTap(owner);
      await owner.dispose();
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);

      PcmTap.debugResetDefaultPortStateForTesting();
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.idle);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
    });
  });
}

/// Captures every `debugPrint` line for the current test and restores the
/// previous printer during teardown.
List<String> _captureDebugPrint() {
  final previous = debugPrint;
  final lines = <String>[];
  debugPrint = (String? message, {int? wrapWidth}) {
    lines.add(message ?? '');
  };
  addTearDown(() => debugPrint = previous);
  return lines;
}

/// Starts a default-port tap under the test runner while guarding against
/// any accidental bind of the production port.
Future<void> _startSkippedDefaultPortTap(PcmTap tap) async {
  var binds = 0;
  await IOOverrides.runZoned(
    () => tap.start(),
    serverSocketBind:
        (address, port, {backlog = 0, v6Only = false, shared = false}) async {
          binds++;
          throw StateError('the default port must not bind in tests');
        },
  );
  expect(binds, 0, reason: 'the default port must never bind in tests');
}

/// Allocates a loopback TCP port chosen by the OS: bind to port 0, read the
/// assigned port, then release it so [PcmTap] can bind it.
Future<int> _allocatePort() async {
  while (true) {
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();
    if (port != PcmTap.defaultPort) return port;
  }
}

Future<bool> _waitFor(bool Function() predicate, Duration timeout) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  return true;
}

/// In-memory [ServerSocket] double for bind-failure, retry and late-bind
/// cases that never open a real socket.
class _FakeServerSocket extends Stream<Socket> implements ServerSocket {
  @override
  final InternetAddress address = InternetAddress.loopbackIPv4;

  @override
  final int port = 0;

  final StreamController<Socket> _accepted = StreamController<Socket>();
  int listenCalls = 0;
  int closeCalls = 0;
  bool closed = false;

  @override
  bool get isBroadcast => false;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    listenCalls++;
    return _accepted.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<ServerSocket> close() {
    closeCalls++;
    closed = true;
    if (!_accepted.isClosed) {
      unawaited(_accepted.close());
    }
    return Future<ServerSocket>.value(this);
  }
}
