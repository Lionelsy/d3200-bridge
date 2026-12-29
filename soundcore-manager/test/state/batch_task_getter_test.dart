// Batch task getter contract: the controller folds the legacy `BatchProgress`
// kind into a running snapshot, folds the virtual cancel getters, and
// synthesizes the preparing phase while a download or transcription batch is
// active before its first progress. A delete batch that owns the slot wins
// over folded progress until it clears the slot.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'batchTask folds progress and cancel flags and synthesizes preparing',
    () {
      final c = _ProbeController();
      addTearDown(c.dispose);

      expect(c.batchTask, isNull);

      c.progress = const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 2,
        total: 5,
        label: 'first.opus',
        canCancel: true,
      );
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.bleDownload,
          phase: BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'first.opus',
        ),
      );

      c.bleCancel = true;
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.bleDownload,
          phase: BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'first.opus',
          cancelRequested: true,
        ),
      );
      // The transcription cancel getter is not folded into a download snapshot.
      c
        ..bleCancel = false
        ..transcribeCancel = true;
      expect(c.batchTask?.cancelRequested, isFalse);
      c.transcribeCancel = false;

      c.progress = const BatchProgress(
        kind: BatchProgressKind.localTranscribe,
        index: 1,
        total: 3,
        label: 'second.opus',
        canCancel: true,
      );
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localTranscribe,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 3,
          label: 'second.opus',
        ),
      );
      c.transcribeCancel = true;
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localTranscribe,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 3,
          label: 'second.opus',
          cancelRequested: true,
        ),
      );
      c
        ..progress = null
        ..transcribeCancel = false;
      expect(c.batchTask, isNull);

      // Active before the first progress: a preparing snapshot is synthesized.
      c.bleActive = true;
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.bleDownload,
          phase: BatchTaskPhase.preparing,
        ),
      );
      c.bleCancel = true;
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.bleDownload,
          phase: BatchTaskPhase.preparing,
          cancelRequested: true,
        ),
      );
      c
        ..bleActive = false
        ..bleCancel = false
        ..transcribeActive = true;
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localTranscribe,
          phase: BatchTaskPhase.preparing,
        ),
      );
      c.transcribeCancel = true;
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.localTranscribe,
          phase: BatchTaskPhase.preparing,
          cancelRequested: true,
        ),
      );
      c
        ..transcribeActive = false
        ..transcribeCancel = false;
      expect(c.batchTask, isNull);
    },
  );

  test(
    'batchTask returns the owned delete snapshot before folded progress',
    () async {
      final ble = _FakeBle()..deviceFiles[100] = 60;
      final c = _ProbeController(ble: ble);
      addTearDown(c.dispose);
      c
        ..connected = true
        ..encryptReady = true
        ..autoRealtime = false
        ..files = [OfflineFileEntry(fileId: 100, sizeBytes: 60)];
      c.progress = const BatchProgress(
        kind: BatchProgressKind.bleDownload,
        index: 2,
        total: 5,
        label: 'other.opus',
        canCancel: true,
      );
      c.bleCancel = true;

      final pending = c.deleteDeviceFilesConfirmed(const [100]);
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.deviceDelete,
          phase: BatchTaskPhase.running,
          index: 1,
          total: 1,
        ),
        reason: 'the delete batch takes the slot synchronously',
      );

      await _until(
        () => ble.deleteFrames.isNotEmpty,
        reason: 'delete write issued',
      );
      expect(c.batchTask?.kind, BatchTaskKind.deviceDelete);
      ble
        ..deviceFiles.remove(100)
        ..emitDeleteAck(success: true);
      final outcome = await pending;
      expect(outcome.deleted, 1);
      expect(outcome.failed, isEmpty);

      // Once the owned snapshot is cleared, folded progress is visible again.
      expect(
        c.batchTask,
        const BatchTaskSnapshot(
          kind: BatchTaskKind.bleDownload,
          phase: BatchTaskPhase.running,
          index: 2,
          total: 5,
          label: 'other.opus',
          cancelRequested: true,
        ),
      );
    },
  );
}

class _ProbeController extends RecorderController {
  _ProbeController({super.ble})
    : super(
        loadPersistedState: false,
        opusSampleProbe: (_) async => OpusSampleVerdict.ok,
        deviceDeleteAckQuietWindow: Duration.zero,
        fileListQuietWindow: Duration.zero,
        deviceDeleteFlushDelay: const Duration(milliseconds: 10),
        deviceDeleteRetryDelays: const [Duration(milliseconds: 10)],
      );

  BatchProgress? progress;
  bool bleActive = false;
  bool bleCancel = false;
  bool transcribeActive = false;
  bool transcribeCancel = false;

  @override
  BatchProgress? get batchProgress => progress;

  @override
  bool get bleBatchDownloadActive => bleActive;

  @override
  bool get bleBatchDownloadCancelRequested => bleCancel;

  @override
  bool get batchTranscriptionActive => transcribeActive;

  @override
  bool get batchTranscriptionCancelRequested => transcribeCancel;
}

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 4),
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

  List<List<int>> get deleteFrames =>
      writes.where(_isDelete).toList(growable: false);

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
