// The workbench header subtitle keeps the connection state for batch outcome
// statuses so batch-completion copy belongs to the inline task strip; an
// ordinary operation status still owns the subtitle.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/theme/app_theme.dart';
import 'package:anker_recorder/ui/screens/home_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> pumpHome(
    WidgetTester tester,
    RecorderController controller,
  ) async {
    tester.view.physicalSize = const Size(800, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      ChangeNotifierProvider.value(
        value: controller,
        child: MaterialApp(theme: AppTheme.light, home: const HomeScreen()),
      ),
    );
    await tester.pump();
  }

  testWidgets(
    'a batch outcome status leaves the workbench subtitle on the connected state',
    (tester) async {
      final zh = lookupAppLocalizations(const Locale('zh'));
      late _HeaderController c;
      // Build the controller and run the batch inside the real-async zone:
      // the fake BLE replies on timers/microtasks that the widget test's
      // FakeAsync zone would otherwise never advance while awaited.
      await tester.runAsync(() async {
        final ble = _FakeBle()..deviceFiles[100] = 60;
        c = _HeaderController(ble: ble);
        c
          ..connected = true
          ..encryptReady = true
          ..phase = AppPhase.ready
          ..files = [OfflineFileEntry(fileId: 100, sizeBytes: 60)];
        final outcome = await c.deleteDeviceFilesConfirmed(const [100]);
        expect(outcome.deleted, 1);
      });
      addTearDown(c.dispose);
      expect(c.statusKind, StatusKind.batchOutcome);
      expect(c.statusMessage, zh.libraryDeletedDeviceCount(1));

      await pumpHome(tester, c);

      expect(find.text('已连接'), findsOneWidget);
      expect(find.text(zh.libraryDeletedDeviceCount(1)), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an ordinary operation status still owns the subtitle', (
    tester,
  ) async {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final c = _HeaderController(ble: _FakeBle())..connected = true;
    addTearDown(c.dispose);

    await pumpHome(tester, c);
    c
      ..statusMessage = M.deletingProgress(1, 2).text(zh)
      ..notifyListeners();
    await tester.pump();

    expect(c.statusKind, isNull);
    expect(find.text(zh.statusDeletingProgress(1, 2)), findsOneWidget);
    expect(find.text('已连接'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

class _HeaderController extends RecorderController {
  _HeaderController({required BleService ble})
    : super(
        loadPersistedState: false,
        ble: ble,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        audioProfileSink: (_) async {},
        deviceDeleteAckQuietWindow: Duration.zero,
        fileListQuietWindow: Duration.zero,
        deviceDeleteFlushDelay: const Duration(milliseconds: 10),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 10)],
      );

  @override
  Future<void> refreshFilesOnTabEnter() async {}
}

class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  Duration deleteAckDelay = const Duration(milliseconds: 5);
  Duration listPageDelay = const Duration(milliseconds: 5);

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('not connected');
    writes.add(List<int>.from(frame));
    if (_isListRequest(frame)) {
      final snapshot = Map<int, int>.of(deviceFiles);
      Future<void>.delayed(listPageDelay, () {
        if (!connectedFlag) return;
        emitListPage(snapshot);
      });
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      Future<void>.delayed(deleteAckDelay, () {
        if (!connectedFlag) return;
        deviceFiles.remove(id);
        emitDeleteAck(success: true);
      });
    }
  }

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  void emitDeleteAck({required bool success}) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: success ? 1 : 0,
        cmdType: 0x1A,
        cmdId: 0x10,
        payload: Uint8List(0),
      ),
    );
  }

  void emitListPage(Map<int, int> entries) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var o = 2;
    for (final entry in entries.entries) {
      data.setUint32(o, entry.key, Endian.little);
      o += 4;
      data.setUint32(o, entry.key + 1, Endian.little);
      o += 4;
      data.setUint32(o, entry.value, Endian.little);
      o += 4;
    }
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1B,
        cmdId: 0x0E,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

int _deleteFileId(List<int> frame) =>
    frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);
