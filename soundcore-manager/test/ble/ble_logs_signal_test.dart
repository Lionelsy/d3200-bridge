// Diagnostic BLE logs are data, not UI.
//
// `BleService` forwards a line for every advertisement match, every command and
// every 50th RX packet. The controller kept the list and notified its listeners
// for each line — although nothing in the UI reads `logs`, so every line
// rebuilt the whole app for nothing, next to the 50 Hz realtime path. The list
// is still recorded (it is the only in-app transcript of a session); the
// notification is what must not happen.
//
// Host only: a fake transport with a local log stream.

import 'dart:async';

import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a diagnostic log is recorded without notifying listeners', (
    tester,
  ) async {
    final ble = _FakeBle();
    final c = RecorderController(ble: ble, loadPersistedState: false);
    addTearDown(c.dispose);

    // Let the player/ASR startup state edges settle before counting.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    var notifies = 0;
    c.addListener(() => notifies++);
    expect(notifies, 0, reason: 'startup notifications must have settled');

    for (var i = 0; i < 90; i++) {
      ble.emitLog('log-$i');
      await tester.pump();
    }

    expect(
      notifies,
      0,
      reason: 'the log stream must not rebuild the tree',
    );
    expect(c.logs.first, 'log-89', reason: 'newest line first');
    expect(
      c.logs.length,
      80,
      reason: 'the in-memory transcript stays bounded',
    );
    expect(c.logs.last, 'log-10');
  });
}

class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _scanResults = StreamController<List<ScannedDevice>>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final _logs = StreamController<String>.broadcast();

  @override
  Stream<DecodedPacket> get packets => _packets.stream;

  @override
  Stream<List<ScannedDevice>> get scanResults => _scanResults.stream;

  @override
  Stream<bool> get connectionState => _connection.stream;

  @override
  Stream<String> get logs => _logs.stream;

  @override
  bool get isConnected => false;

  @override
  bool get isConnecting => false;

  @override
  int get adsSeen => 0;

  @override
  int get rxSeq => 0;

  @override
  Future<void> writeCommand(List<int> frame) async {}

  void emitLog(String line) {
    if (!_logs.isClosed) _logs.add(line);
  }

  @override
  Future<void> dispose() async {
    await _packets.close();
    await _scanResults.close();
    await _connection.close();
    await _logs.close();
  }
}
