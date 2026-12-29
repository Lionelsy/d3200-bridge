// Wiring of the app's own PCM listener into the bridge health precondition:
// the production entry point attaches the controller tap state before the
// bridge starts, both ASR loopback sessions check the default-port slot before
// connecting, and a disposed default-port listener closes that slot.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: depend_on_referenced_packages
import 'package:fake_async/fake_async.dart';
import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/platform/asr_config.dart';
import 'package:anker_recorder/platform/asr_secret_store.dart';
import 'package:anker_recorder/platform/asr_service.dart';
import 'package:anker_recorder/platform/asr_transport.dart';
import 'package:anker_recorder/state/asr_secret_save_journal.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const String _waitingLog = '[ASR] app PCM listener not bound; waiting';

void _discardLog(String message) {}

/// HTTP client that answers every probe request in memory; the session tests
/// never touch the network.
class _OkHttpClient extends AsrHttpClient {
  @override
  Future<AsrHttpResult> get(
    Uri uri, {
    String? bearer,
    Duration timeout = const Duration(seconds: 15),
  }) async => AsrHttpResult(
    statusCode: 200,
    body: Uint8List.fromList(utf8.encode('{"status":"ok"}')),
  );

  @override
  void close() {}
}

/// Secret-save journal that reports no pending save without touching disk.
class _NullSaveJournal extends AsrSecretSaveJournal {
  const _NullSaveJournal();

  @override
  Future<AsrSecretSaveRecord?> read() async => null;
}

/// Loopback audio socket returned by the connect override: the session calls
/// [setOption] and [listen]; the test closes it to deliver the EOF production
/// delivers when the listener goes away.
class _FakeSessionSocket extends Stream<Uint8List> implements Socket {
  final StreamController<Uint8List> _incoming = StreamController<Uint8List>();
  int listenCalls = 0;
  int destroyCalls = 0;

  void closeFromPeer() {
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  @override
  bool get isBroadcast => false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    listenCalls++;
    return _incoming.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  void destroy() {
    destroyCalls++;
    if (!_incoming.isClosed) unawaited(_incoming.close());
  }

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  InternetAddress get remoteAddress => InternetAddress.loopbackIPv4;

  @override
  int get port => PcmTap.defaultPort;

  @override
  int get remotePort => PcmTap.defaultPort;

  @override
  Encoding get encoding => utf8;

  @override
  set encoding(Encoding value) {}

  @override
  void add(List<int> data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<List<int>> stream) async {}

  @override
  Future<void> close() async {}

  @override
  Future<void> get done => Future<void>.value();

  @override
  Future<void> flush() async {}

  @override
  void write(Object? object) {}

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) {}

  @override
  void writeCharCode(int charCode) {}

  @override
  void writeln([Object? object = '']) {}

  @override
  Uint8List getRawOption(RawSocketOption option) => Uint8List(0);

  @override
  void setRawOption(RawSocketOption option) {}
}

AsrService _asrService({required int pcmPort, List<String>? logs}) {
  return AsrService.forTesting(
    settingsLoader: () async => AsrSettings(
      enabled: true,
      baseUrl: 'http://127.0.0.1:9',
      mode: AsrMode.batch,
      chunkSeconds: 60,
      timeoutMs: 3000,
    ),
    settingsSaver: (_) async {},
    secretStore: MemoryAsrSecretStore(),
    httpClient: _OkHttpClient(),
    pcmPort: pcmPort,
    tailDrain: Duration.zero,
    finalTimeout: const Duration(seconds: 1),
    saveJournal: const _NullSaveJournal(),
    logSink: logs?.add ?? _discardLog,
  );
}

Future<void> _until(
  bool Function() condition, {
  required String reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for $reason');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<int> _allocatePort() async {
  final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = probe.port;
  await probe.close();
  return port;
}

void _resetDefaultPortSlot() {
  PcmTap.debugResetDefaultPortStateForTesting();
  addTearDown(PcmTap.debugResetDefaultPortStateForTesting);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('main.dart attaches the controller tap state before starting the bridge', () {
    final lines = File('lib/main.dart').readAsLinesSync();
    final timelineLine = lines.indexWhere(
      (line) => line.contains(
        'BridgeService.instance.attachStartupTimeline(startup);',
      ),
    );
    final startLine = lines.indexWhere(
      (line) => line.contains('bridge.start('),
    );
    expect(timelineLine, greaterThanOrEqualTo(0));
    expect(startLine, greaterThan(timelineLine));
    expect(
      startLine - timelineLine,
      2,
      reason:
          'exactly one line sits between the timeline attach and bridge.start',
    );
    expect(
      lines[timelineLine + 1],
      '  bridge.attachPcmSource(controller.pcmTapState);',
    );
  });

  test(
    'the controller exposes its injected tap state as a listenable',
    () async {
      late RecorderController controller;
      await IOOverrides.runZoned(
        () async {
          final tap = PcmTap(port: 0);
          controller = RecorderController(
            loadPersistedState: false,
            pcmTap: tap,
          );
        },
        serverSocketBind:
            (
              address,
              port, {
              backlog = 0,
              v6Only = false,
              shared = false,
            }) async {
              throw const SocketException('simulated bind failure');
            },
      );
      addTearDown(controller.dispose);
      await _until(
        () => controller.pcmTapState.value == PcmTapState.failed,
        reason: 'the injected tap bind failure reaches the controller state',
      );
      expect(controller.pcmTapState.value, PcmTapState.failed);
      expect(controller.pcmTapState, isA<ValueListenable<PcmTapState>>());
      controller.dispose();
      expect(
        controller.pcmTapState.value,
        PcmTapState.idle,
        reason: 'dispose resets the tap state synchronously',
      );
    },
  );

  test('both ASR session parts check the listener slot before connecting to the PCM port', () {
    for (final path in const [
      'lib/platform/asr_service/take_session.dart',
      'lib/platform/asr_service/profile_take_session.dart',
    ]) {
      final source = File(path).readAsStringSync();
      final methodStart = source.indexOf(
        'Future<void> _connectAudio() async {',
      );
      final guard = source.indexOf('PcmTap.clientMayConnect(pcmPort)');
      final connect = source.indexOf('Socket.connect(');
      expect(methodStart, greaterThanOrEqualTo(0), reason: path);
      expect(
        guard,
        greaterThan(methodStart),
        reason: '$path must gate the loopback connect on the listener slot',
      );
      expect(
        connect,
        greaterThan(guard),
        reason: '$path must check the slot before Socket.connect',
      );
      expect(
        source.substring(methodStart, guard),
        contains('if (_finished'),
        reason: '$path keeps the stopping early return ahead of the guard',
      );
      final gateBody = source.substring(guard, connect);
      expect(gateBody, contains('_audioAttempts++'));
      expect(gateBody, contains('_audioAttempts == 1'));
      expect(gateBody, contains("'$_waitingLog'"));
      expect(gateBody, contains('_scheduleAudioReconnect()'));
      expect(gateBody, contains('return;'));
    }
  });

  test('a default-port session waits while the listener slot is failed and connects once it reopens', () {
    _resetDefaultPortSlot();
    fakeAsync((async) {
      PcmTap.debugSetDefaultPortStateForTesting(PcmTapState.failed);
      final logs = <String>[];
      final service = _asrService(pcmPort: PcmTap.defaultPort, logs: logs);
      try {
        service.start();
        async.flushMicrotasks();
        expect(service.health.value, AsrServiceHealth.ready);

        final connects = <int>[];
        IOOverrides.runZoned(
          () {
            service.startTake(901);
            async.flushMicrotasks();
            expect(
              connects,
              isEmpty,
              reason: 'the failed slot blocks the first connect attempt',
            );
            expect(
              logs
                  .where((line) => line.contains('app PCM listener not bound'))
                  .length,
              1,
              reason: 'the first blocked attempt logs once',
            );
            async.elapse(const Duration(milliseconds: 300));
            expect(
              connects,
              isEmpty,
              reason: 'zero connect calls during the first 300 ms',
            );

            PcmTap.debugSetDefaultPortStateForTesting(PcmTapState.listening);
            async.elapse(const Duration(milliseconds: 499));
            expect(connects, <int>[
              PcmTap.defaultPort,
            ], reason: 'the retry at 400 ms connects exactly once');
            expect(
              logs
                  .where((line) => line.contains('app PCM listener not bound'))
                  .length,
              1,
              reason: 'later blocked attempts do not repeat the log',
            );
            async.elapse(const Duration(milliseconds: 1));
            expect(connects, hasLength(1));
            async.elapse(const Duration(milliseconds: 399));
            expect(
              connects,
              hasLength(1),
              reason: 'the next ladder step is at 1200 ms',
            );
            async.elapse(const Duration(milliseconds: 1));
            expect(
              connects,
              hasLength(2),
              reason:
                  'the ladder continues at 1200 ms after the failed connect',
            );
          },
          socketConnect:
              (host, port, {sourceAddress, sourcePort = 0, timeout}) async {
                connects.add(port);
                throw const SocketException('no listener in this test');
              },
        );
      } finally {
        unawaited(service.dispose());
        async.flushMicrotasks();
      }
    });
  });

  test('non-default PCM ports always attempt a connection while the default-port slot is failed', () async {
    _resetDefaultPortSlot();
    final ephemeralPort = await _allocatePort();
    final tap = PcmTap(port: ephemeralPort);
    addTearDown(tap.dispose);
    expect(tap.port, isNot(PcmTap.defaultPort));
    fakeAsync((async) {
      PcmTap.debugSetDefaultPortStateForTesting(PcmTapState.failed);
      final ports = <int>[0, 1, tap.port];
      for (var i = 0; i < ports.length; i++) {
        final port = ports[i];
        final service = _asrService(pcmPort: port);
        try {
          service.start();
          async.flushMicrotasks();
          expect(service.health.value, AsrServiceHealth.ready);
          final connects = <int>[];
          IOOverrides.runZoned(
            () {
              service.startTake(910 + i);
              async.flushMicrotasks();
            },
            socketConnect:
                (host, p, {sourceAddress, sourcePort = 0, timeout}) async {
                  connects.add(p);
                  throw const SocketException('no listener in this test');
                },
          );
          expect(
            connects,
            contains(port),
            reason: 'port $port must bypass the default-port guard',
          );
          expect(connects.every((p) => p == port), isTrue);
        } finally {
          unawaited(service.dispose());
          async.flushMicrotasks();
        }
      }
    });
  });

  test('stopping a blocked session records nothing more and arms no timer', () {
    _resetDefaultPortSlot();
    fakeAsync((async) {
      PcmTap.debugSetDefaultPortStateForTesting(PcmTapState.failed);
      final logs = <String>[];
      final service = _asrService(pcmPort: PcmTap.defaultPort, logs: logs);
      try {
        service.start();
        async.flushMicrotasks();
        expect(service.health.value, AsrServiceHealth.ready);

        final connects = <int>[];
        IOOverrides.runZoned(
          () {
            service.startTake(903);
            async.flushMicrotasks();
            async.elapse(const Duration(milliseconds: 300));
            expect(connects, isEmpty);
            expect(
              logs
                  .where((line) => line.contains('app PCM listener not bound'))
                  .length,
              1,
            );

            service.stopTake(903);
            async.flushMicrotasks();
            expect(
              async.pendingTimers,
              isEmpty,
              reason: 'a stopped session arms no reconnect timer',
            );
            async.elapse(const Duration(seconds: 5));
            expect(
              connects,
              isEmpty,
              reason: 'a stopped session must not retry the loopback connect',
            );
            expect(
              logs
                  .where((line) => line.contains('app PCM listener not bound'))
                  .length,
              1,
            );
          },
          socketConnect:
              (host, port, {sourceAddress, sourcePort = 0, timeout}) async {
                connects.add(port);
                throw const SocketException('no listener in this test');
              },
        );
      } finally {
        unawaited(service.dispose());
        async.flushMicrotasks();
      }
    });
  });

  test('a disposed default-port listener closes the slot and blocks session reconnects until another listener starts', () {
    _resetDefaultPortSlot();
    fakeAsync((async) {
      final tap = PcmTap();
      addTearDown(tap.dispose);
      unawaited(tap.start());
      async.flushMicrotasks();
      expect(tap.state.value, PcmTapState.skipped);
      expect(tap.enabled, isFalse);
      expect(PcmTap.debugDefaultPortSlotStateForTesting, PcmTapState.skipped);
      expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);

      final logs = <String>[];
      final service = _asrService(pcmPort: PcmTap.defaultPort, logs: logs);
      try {
        service.start();
        async.flushMicrotasks();
        expect(service.health.value, AsrServiceHealth.ready);

        final connects = <int>[];
        final sockets = <_FakeSessionSocket>[];
        IOOverrides.runZoned(
          () {
            service.startTake(904);
            async.flushMicrotasks();
            expect(
              connects,
              <int>[PcmTap.defaultPort],
              reason: 'the session records its first connect while the slot is open',
            );
            expect(sockets, hasLength(1));
            expect(sockets.single.listenCalls, 1);

            unawaited(tap.dispose());
            async.flushMicrotasks();
            expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isFalse);
            expect(
              PcmTap.debugDefaultPortSlotStateForTesting,
              PcmTapState.idle,
            );

            // The accepted-side socket is not owned by the tap in this fake;
            // closing it here delivers what production delivers on dispose.
            sockets.single.closeFromPeer();
            async.flushMicrotasks();
            async.elapse(const Duration(seconds: 1));
            expect(
              connects,
              <int>[PcmTap.defaultPort],
              reason: 'no reconnect may reach the default port while the slot is closed',
            );
            expect(
              logs
                  .where((line) => line.contains('app PCM listener not bound'))
                  .length,
              1,
              reason: 'the first blocked reconnect logs once',
            );

            final reopened = PcmTap();
            addTearDown(reopened.dispose);
            unawaited(reopened.start());
            async.flushMicrotasks();
            expect(reopened.state.value, PcmTapState.skipped);
            expect(PcmTap.clientMayConnect(PcmTap.defaultPort), isTrue);
            expect(
              PcmTap.debugDefaultPortSlotStateForTesting,
              PcmTapState.skipped,
            );
          },
          socketConnect:
              (host, port, {sourceAddress, sourcePort = 0, timeout}) async {
                connects.add(port);
                final socket = _FakeSessionSocket();
                sockets.add(socket);
                return socket;
              },
        );
      } finally {
        unawaited(service.dispose());
        async.flushMicrotasks();
      }
    });
  });
}
