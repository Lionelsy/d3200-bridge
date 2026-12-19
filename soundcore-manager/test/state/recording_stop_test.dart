import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('stop sends 0x82 00 and falls back to stopped', (tester) async {
    final ble = _RecordingBleService();
    final controller = RecorderController(ble: ble, loadPersistedState: false)
      ..connected = true
      ..phase = AppPhase.ready
      ..recording = true;
    addTearDown(() async {
      controller.dispose();
      await Future<void>.delayed(Duration.zero);
    });

    await controller.stopRecord();

    expect(
      ble.writtenFrames.any(
        (frame) =>
            frame.length > 9 &&
            frame[5] == 0x18 &&
            frame[6] == 0x82 &&
            frame[9] == 0x00,
      ),
      isTrue,
    );

    await tester.pump(const Duration(seconds: 3));
    expect(controller.recording, isFalse);
  });

  test('stop status frame ends the recording', () async {
    final ble = _RecordingBleService();
    final controller = RecorderController(ble: ble, loadPersistedState: false)
      ..connected = true
      ..phase = AppPhase.ready
      ..recording = true;
    addTearDown(() async {
      controller.dispose();
      await Future<void>.delayed(Duration.zero);
    });

    // Observed from firmware 04.92: status 0, flag 1, duration 20 s LE.
    ble.emitPacket(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList(const [
          0x00,
          0x01,
          0x14,
          0x00,
          0x00,
          0x00,
          0x00,
          0x00,
          0x00,
          0x00,
        ]),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    expect(controller.recording, isFalse);
  });

  testWidgets('pause sends 0x82 02 and keeps the take open until stop', (
    tester,
  ) async {
    final ble = _RecordingBleService();
    final controller = RecorderController(ble: ble, loadPersistedState: false)
      ..connected = true
      ..phase = AppPhase.ready
      ..recording = true;
    controller.handleRealtimeStateForTesting(
      const RealtimeStreamState(active: true, fileId: 101),
    );
    addTearDown(() async {
      controller.dispose();
      await Future<void>.delayed(Duration.zero);
    });

    await controller.pauseRecord();

    expect(
      ble.writtenFrames.any(
        (frame) =>
            frame.length > 9 &&
            frame[5] == 0x18 &&
            frame[6] == 0x82 &&
            frame[9] == 0x02,
      ),
      isTrue,
    );
    expect(controller.recording, isFalse);

    // The device is still holding the paused take open; a later stop must
    // finalize it with 0x82 00.
    controller.recording = true;
    await controller.stopRecord();

    expect(
      ble.writtenFrames.last.length > 9 &&
          ble.writtenFrames.last[5] == 0x18 &&
          ble.writtenFrames.last[6] == 0x82 &&
          ble.writtenFrames.last[9] == 0x00,
      isTrue,
    );
    await tester.pump(const Duration(seconds: 3));
  });
}

class _RecordingBleService extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final _connectionState = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();
  final writtenFrames = <List<int>>[];

  void emitPacket(DecodedPacket packet) => _packets.add(packet);

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<bool> get connectionState => _connectionState.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  bool get isConnected => true;

  @override
  Future<void> writeCommand(List<int> frame) async {
    writtenFrames.add(List<int>.from(frame));
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _scanResults.close();
    await _connectionState.close();
    await _logs.close();
  }
}
