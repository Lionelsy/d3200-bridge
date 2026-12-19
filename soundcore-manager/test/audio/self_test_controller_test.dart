// The self-test goes through the ordinary App take, with ownership.
//
// The runner never guesses a take token. The controller injects the token it
// minted *for the self-test's own start attempt* (an opaque attempt id), so a
// queued self-test that is superseded by a normal start can never stop the
// user's take. These tests drive the real `RecorderController` start/stop flow
// against a fake BLE link:
//
//   * exactly one `0x18/82 01` and one `0x18/82 00` for a completed self-test;
//   * a normal start that takes over the queued self-test sends no stop;
//   * cancelling the queued self-test only drops the queue (no start/stop);
//   * PCM windows update the narrow level without a controller notification.
//
// No socket, real port or device is involved: the probe answers with a
// synthetic `device_info` packet.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/live_level_meter.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/self_test.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _const(int count, int amplitude) {
  final data = ByteData(count * 2);
  for (var i = 0; i < count; i++) {
    data.setInt16(i * 2, amplitude, Endian.little);
  }
  return data.buffer.asUint8List();
}

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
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

RecorderController _controller(_SelfTestBle ble) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    deviceStartProbeTimeout: const Duration(milliseconds: 200),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 20)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(seconds: 1),
    audioProfileSink: (_) async {},
  )
    ..connected = true
    ..encryptReady = true
    ..autoRealtime = false
    ..phase = AppPhase.ready;
  addTearDown(controller.dispose);
  return controller;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a self-test start injects the token for its own attempt and stops only '
      'that take', () async {
    final ble = _SelfTestBle();
    final c = _controller(ble);

    // A stale level from before the take must be cleared by the take start.
    c.handleRealtimePcmForTesting(_const(4800, 16384));
    expect(c.liveInputLevel.value.litBars, 4);

    await c.startSelfTest();
    await _until(() => c.recording, reason: 'the self-test take is recording');

    expect(
      c.liveInputLevel.value,
      LiveLevel.silent,
      reason: 'the new take resets the level before its first audio window',
    );
    expect(c.selfTestState.value.phase, SelfTestPhase.waiting);
    expect(ble.startFrames, 1);

    c.handleRealtimePcmForTesting(_const(4800, 16384));
    expect(c.selfTestState.value.phase, SelfTestPhase.recording);

    await _until(
      () => c.selfTestState.value.phase == SelfTestPhase.stopping,
      reason: 'the 3 s measure window ends and stops the take',
    );
    expect(ble.startFrames, 1);
    expect(ble.stopFrames, 1);

    c.handleRealtimeStateForTesting(const RealtimeStreamState(active: false));
    expect(c.selfTestState.value.phase, SelfTestPhase.done);
    expect(c.selfTestState.value.verdict, SelfTestVerdict.ok);
    expect(ble.stopFrames, 1, reason: 'the final must not send a second stop');
  });

  test('a normal start that takes over the queued self-test never stops that '
      'take', () async {
    final ble = _SelfTestBle();
    final c = _controller(ble);

    // A previous take still owns the live transport, so the self-test start is
    // queued behind it (it sends no 01 yet).
    c.realtimeState = const RealtimeStreamState(active: true);
    await c.startSelfTest();
    expect(c.startQueued, isTrue);
    expect(c.selfTestState.value.phase, SelfTestPhase.waiting);
    expect(ble.startFrames, 0);

    // The previous transport ends; the user presses start before the queue
    // flushes. The normal start takes the queue over.
    c.realtimeState = const RealtimeStreamState();
    expect(await c.startRecord(), isTrue);
    await _until(() => c.recording, reason: 'the user take started');

    expect(
      ble.stopFrames,
      0,
      reason:
          'the superseded self-test must not stop the take the user just '
          'started (the old token never belonged to it)',
    );
    expect(c.selfTestState.value.phase, SelfTestPhase.failed);
    expect(c.selfTestState.value.failure, SelfTestFailure.superseded);
  });

  test('cancelling a queued self-test writes no stop frame', () async {
    final ble = _SelfTestBle();
    final c = _controller(ble);

    c.realtimeState = const RealtimeStreamState(active: true);
    await c.startSelfTest();
    expect(c.startQueued, isTrue);

    await c.cancelSelfTest();

    expect(c.startQueued, isFalse);
    expect(c.selfTestState.value.phase, SelfTestPhase.done);
    expect(c.selfTestState.value.verdict, SelfTestVerdict.none);
    expect(ble.startFrames, 0);
    expect(ble.stopFrames, 0);
  });

  test('the narrow level signal never notifies controller listeners', () async {
    final ble = _SelfTestBle();
    final c = _controller(ble);

    var notifies = 0;
    c.addListener(() => notifies++);

    c.handleRealtimePcmForTesting(_const(4800, 16384));

    expect(c.liveInputLevel.value.litBars, 4);
    expect(
      notifies,
      0,
      reason: '10 Hz level windows must not rebuild every controller watcher',
    );
  });
}

class _SelfTestBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = [];

  bool connectedFlag = true;

  /// `null` means "never answer getDeviceInfo" (probe timeout).
  bool? deviceInfoRecording = false;

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  bool get isConnected => connectedFlag;

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The controller arms the start probe only after this write completes;
        // a microtask would land before the probe exists and be dropped.
        Timer.run(() {
          if (!_packets.isClosed) emitDeviceInfo(recording);
        });
      }
    }
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _connection.close();
  }

  int get startFrames => writes
      .where((frame) => _sameFrame(frame, DeviceCommands.startRecord()))
      .length;

  int get stopFrames => writes
      .where((frame) => _sameFrame(frame, DeviceCommands.stopRecord()))
      .length;

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0; // connect status
    raw[10] = 8; // battery bucket
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0; // recording bit
    _packets.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }
}
