// Controller-level integration of the app's PCM listener with bridge health:
// the controller injects its tap, attaches the tap state to the bridge
// service exactly like the production entry point, and its health follows the
// bind failure and the automatic recovery through the retry ladder.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:anker_recorder/audio/pcm_tap.dart';
import 'package:anker_recorder/platform/bridge_health.dart';
import 'package:anker_recorder/platform/bridge_health_wiring.dart';
import 'package:anker_recorder/platform/bridge_service.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

const String _engineReady =
    'pcm2blackhole ready: soundcore Work id=42 out=48000Hz/2ch';
const String _connectedLine = '[Bridge] connected to 127.0.0.1:17890';
const String _monitorLine =
    '[Bridge] monitor listening on soundcore Work 48000.0Hz/2ch';

/// Fake helper process whose stderr lines are emitted by the test.
class _FakeProcess implements Process {
  @override
  final int pid = 4242;

  final StreamController<List<int>> _stdout = StreamController<List<int>>();
  final StreamController<List<int>> _stderr = StreamController<List<int>>();
  final StreamController<List<int>> _stdin = StreamController<List<int>>();
  final Completer<int> _exitCode = Completer<int>();
  final List<ProcessSignal> kills = <ProcessSignal>[];
  late final IOSink _stdinSink = IOSink(_stdin.sink);

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  IOSink get stdin => _stdinSink;

  @override
  Future<int> get exitCode => _exitCode.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    kills.add(signal);
    if (signal == ProcessSignal.sigterm) finish(-15);
    return true;
  }

  void line(String text) {
    if (_stderr.isClosed) return;
    _stderr.add(utf8.encode('$text\n'));
  }

  void finish(int code) {
    if (_exitCode.isCompleted) return;
    _exitCode.complete(code);
    if (!_stderr.isClosed) unawaited(_stderr.close());
    if (!_stdout.isClosed) unawaited(_stdout.close());
  }
}

class _FakeServerSocket extends Stream<Socket> implements ServerSocket {
  _FakeServerSocket(this.port);

  final StreamController<Socket> _controller = StreamController<Socket>();
  int listenCalls = 0;
  int closeCalls = 0;

  @override
  final int port;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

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
    return _controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<ServerSocket> close() async {
    closeCalls++;
    if (!_controller.isClosed) await _controller.close();
    return this;
  }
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('controller bridge health follows a failed listener bind and recovers through the retry ladder', () async {
    final dir = Directory.systemTemp.createTempSync('pcm_source_controller_');
    final profileFile = File('${dir.path}/audio_profile.json');
    final logFile = File('${dir.path}/soundcore-bridge.log');
    final logs = <String>[];
    final processes = <_FakeProcess>[];
    final servers = <_FakeServerSocket>[];
    var bindCalls = 0;
    var failBind = true;
    late PcmTap tap;
    late RecorderController controller;
    late BridgeService bridge;
    VoidCallback? release;

    addTearDown(() async {
      release?.call();
      await bridge.stop();
      controller.dispose();
      await tap.dispose();
      for (final process in processes) {
        process.finish(0);
      }
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    await IOOverrides.runZoned(
      () async {
        tap = PcmTap(port: 0, logSink: logs.add);
        controller = RecorderController(loadPersistedState: false, pcmTap: tap);
      },
      serverSocketBind:
          (address, port, {backlog = 0, v6Only = false, shared = false}) async {
            bindCalls++;
            if (failBind) {
              throw const SocketException('simulated address in use');
            }
            final server = _FakeServerSocket(port);
            servers.add(server);
            return server;
          },
    );
    bridge = BridgeService.forTesting(
      launch: () async {
        final process = _FakeProcess();
        processes.add(process);
        return process;
      },
      retryDelay: const Duration(milliseconds: 50),
      logSink: logs.add,
      profileFile: profileFile,
      logFile: logFile,
    );
    // Same order as the production entry point: attach the tap state before
    // starting the bridge, then push the current health into the controller.
    bridge.attachPcmSource(controller.pcmTapState);
    bridge.start();
    release = wireBridgeHealth(bridge.health, controller);

    await _until(
      () => tap.state.value == PcmTapState.failed,
      reason: 'the first bind attempt fails',
    );
    expect(bindCalls, 1);
    expect(tap.lastError, isA<SocketException>());
    await _until(
      () => controller.bridgeHealth.state == BridgeState.failed,
      reason: 'the controller sees the bind failure',
    );
    expect(controller.pcmTapState.value, PcmTapState.failed);
    expect(controller.bridgeHealth.failureKind, BridgeFailureKind.tcpBind);
    expect(controller.bridgeHealth.endToEndReady, isFalse);
    expect(
      processes,
      isEmpty,
      reason: 'the helper must not spawn while the listener is unbound',
    );

    // Let the listener bind on its first retry (500 ms after the failure).
    failBind = false;
    await _until(
      () => tap.state.value == PcmTapState.listening,
      reason: 'the listener recovers on its retry',
    );
    await _until(
      () => processes.length == 1,
      reason: 'the bridge spawns the helper after recovery',
    );
    final helper = processes.single;
    helper.line(_engineReady);
    helper.line(_connectedLine);
    helper.line(_monitorLine);
    await _until(
      () => controller.bridgeHealth.endToEndReady,
      reason: 'the controller reaches end-to-end ready',
    );
    expect(controller.pcmTapState.value, PcmTapState.listening);
    expect(controller.bridgeHealth.state, BridgeState.ready);
    expect(controller.bridgeHealth.engineAxis, BridgeAxisState.up);
    expect(controller.bridgeHealth.tcpAxis, BridgeAxisState.up);
    expect(controller.bridgeHealth.readbackAxis, BridgeAxisState.up);
    expect(servers, hasLength(1));
    expect(servers.single.listenCalls, 1);
  });

  test('disposing the controller cancels the listener retry timer', () async {
    final logs = <String>[];
    var bindCalls = 0;
    late PcmTap tap;
    late RecorderController controller;

    addTearDown(() async {
      controller.dispose();
      await tap.dispose();
    });

    await IOOverrides.runZoned(
      () async {
        tap = PcmTap(port: 0, logSink: logs.add);
        controller = RecorderController(loadPersistedState: false, pcmTap: tap);
      },
      serverSocketBind:
          (address, port, {backlog = 0, v6Only = false, shared = false}) async {
            bindCalls++;
            throw const SocketException('simulated address in use');
          },
    );
    await _until(
      () => tap.state.value == PcmTapState.failed,
      reason: 'the first bind attempt fails',
    );
    expect(bindCalls, 1);
    expect(controller.pcmTapState.value, PcmTapState.failed);

    controller.dispose();
    expect(
      controller.pcmTapState.value,
      PcmTapState.idle,
      reason: 'the tap state resets synchronously on dispose',
    );
    // The first retry would fire 500 ms after the failure; wait past it.
    await Future<void>.delayed(const Duration(milliseconds: 800));
    expect(
      bindCalls,
      1,
      reason: 'a disposed controller must not retry the listener bind',
    );
  });
}
