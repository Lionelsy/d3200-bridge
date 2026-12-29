// StatusKind.batchOutcome covers the batch-completion messages so the
// workbench header can leave batch results to the inline task strip, while
// controller status strings and message keys/arguments stay unchanged.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/l10n/app_l10n.dart';
import 'package:anker_recorder/l10n/app_messages.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Locale;
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

late AppTestRoot _root;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _root = await installAppTestRoot('anker_batch_outcome_');
    AppSettingsStore.debugFileOverride = _root.settingsFile;
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    await removeAppTestRoot(_root);
  });

  setUp(() {
    AppL10n.apply(const Locale('zh'));
    RecorderController.debugDeleteBeforeUnlinkGate = null;
  });

  tearDown(() {
    RecorderController.debugDeleteBeforeUnlinkGate = null;
  });

  test('the six batch outcome messages carry StatusKind.batchOutcome', () {
    final zh = lookupAppLocalizations(const Locale('zh'));
    final en = lookupAppLocalizations(const Locale('en'));

    final messages = <UserMessage>[
      M.deletedDeviceCount(2),
      M.deletedLocal(2),
      M.deletedWithFailures(2, 1),
      M.batchDownloadStopped,
      M.batchDownloaded(2),
      M.batchDownloadedPartial(2, 1),
    ];
    for (final message in messages) {
      expect(message.statusKind, StatusKind.batchOutcome, reason: message.key);
      expect(message.kind, StatusKind.batchOutcome, reason: message.key);
      expect(message.text(zh), isNotEmpty, reason: message.key);
      expect(message.text(en), isNotEmpty, reason: message.key);
    }

    // Keys, arguments and rendered bodies are unchanged.
    expect(M.deletedDeviceCount(2).key, 'libraryDeletedDeviceCount');
    expect(M.deletedDeviceCount(2).args, const <String, Object>{'count': 2});
    expect(M.deletedDeviceCount(2).text(zh), zh.libraryDeletedDeviceCount(2));
    expect(M.deletedDeviceCount(2).text(en), en.libraryDeletedDeviceCount(2));

    expect(M.deletedLocal(2).key, 'statusDeletedLocal');
    expect(M.deletedLocal(2).args, const <String, Object>{'count': 2});
    expect(M.deletedLocal(2).text(zh), zh.statusDeletedLocal(2));

    expect(M.deletedWithFailures(2, 1).key, 'libraryDeletedWithFailures');
    expect(M.deletedWithFailures(2, 1).args, const <String, Object>{
      'deleted': 2,
      'failed': 1,
    });
    expect(
      M.deletedWithFailures(2, 1).text(zh),
      zh.libraryDeletedWithFailures(2, 1),
    );

    expect(M.batchDownloadStopped.key, 'statusBatchDownloadStopped');
    expect(M.batchDownloadStopped.args, isEmpty);
    expect(M.batchDownloadStopped.text(zh), zh.statusBatchDownloadStopped);

    expect(M.batchDownloaded(2).key, 'statusBatchDownloaded');
    expect(M.batchDownloaded(2).args, const <String, Object>{'count': 2});
    expect(M.batchDownloaded(2).text(zh), zh.statusBatchDownloaded(2));

    expect(M.batchDownloadedPartial(2, 1).key, 'statusBatchDownloadedPartial');
    expect(M.batchDownloadedPartial(2, 1).args, const <String, Object>{
      'downloaded': 2,
      'pending': 1,
    });
    expect(
      M.batchDownloadedPartial(2, 1).text(zh),
      zh.statusBatchDownloadedPartial(2, 1),
    );

    // Neighbouring in-progress messages keep no kind.
    expect(M.deletingProgress(1, 2).statusKind, isNull);
    expect(M.deletingFiles.statusKind, isNull);
    expect(M.deleteResultUnconfirmed.statusKind, isNull);
    expect(M.batchDownloadPreparing.statusKind, isNull);
    expect(M.batchDownloading(1, 2, 'a.opus').statusKind, isNull);
  });

  test('device and local batch deletes set a batchOutcome status', () async {
    final zh = lookupAppLocalizations(const Locale('zh'));

    // Device batch delete.
    final ble = _FakeBle()..deviceFiles[100] = 60;
    final device = _controller(ble)
      ..files = [OfflineFileEntry(fileId: 100, sizeBytes: 60)];
    StatusKind? kindDuringBatch;
    String? statusDuringBatch;
    ble.onListRequest = () {
      kindDuringBatch = device.statusKind;
      statusDuringBatch = device.statusMessage;
    };
    final deviceOutcome = await device.deleteDeviceFilesConfirmed(const [100]);
    expect(deviceOutcome.deleted, 1);
    expect(deviceOutcome.failed, isEmpty);
    expect(
      kindDuringBatch,
      isNull,
      reason: 'the in-progress deleting status is not a batch outcome',
    );
    expect(statusDuringBatch, zh.statusDeletingProgress(1, 1));
    expect(device.statusKind, StatusKind.batchOutcome);
    expect(device.statusMessage, zh.libraryDeletedDeviceCount(1));
    expect(device.errorMessage, isNull);

    // Local batch delete: success.
    final local = _controller(_FakeBle());
    final paths = _writeExports(local, const [1792000011, 1792000012]);
    final localOutcome = await local.deleteLocalExports(paths);
    expect(localOutcome.deleted, 2);
    expect(localOutcome.failed, isEmpty);
    expect(local.statusKind, StatusKind.batchOutcome);
    expect(local.statusMessage, zh.statusDeletedLocal(2));
    expect(local.errorMessage, isNull);

    // Local batch delete: partial failure.
    final partialPaths = _writeExports(local, const [1792000021, 1792000022]);
    final selected = partialPaths.toSet();
    var gateCalls = 0;
    RecorderController.debugDeleteBeforeUnlinkGate = (path) async {
      if (!selected.contains(path)) return;
      gateCalls++;
      if (gateCalls == 2) throw StateError('unlink refused');
    };
    final partialOutcome = await local.deleteLocalExports(partialPaths);
    expect(partialOutcome.deleted, 1);
    expect(partialOutcome.failed, hasLength(1));
    expect(local.statusKind, StatusKind.batchOutcome);
    expect(local.statusMessage, zh.libraryDeletedWithFailures(1, 1));
  });
}

// ── harness ────────────────────────────────────────────────────────────────

RecorderController _controller(
  _FakeBle ble, {
  Duration ackQuietWindow = const Duration(milliseconds: 10),
}) {
  final controller = RecorderController(
    loadPersistedState: false,
    ble: ble,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    audioProfileSink: (_) async {},
    deviceDeleteAckQuietWindow: ackQuietWindow,
    fileListQuietWindow: const Duration(milliseconds: 10),
    fileListPageTimeout: const Duration(seconds: 2),
    fileListRunTimeout: const Duration(seconds: 5),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
  );
  controller
    ..autoRealtime = false
    ..connected = true
    ..encryptReady = true
    ..phase = AppPhase.ready;
  addTearDown(controller.dispose);
  return controller;
}

List<String> _writeExports(RecorderController c, List<int> ids) {
  final exports = _root.exportsDir..createSync(recursive: true);
  final paths = <String>[];
  for (final id in ids) {
    final path = p.join(exports.path, '$id.opus');
    File(path).writeAsBytesSync(List<int>.filled(160, 0x11), flush: true);
    paths.add(path);
    c.localPathsByFileId[id] = path;
  }
  c.exportedPaths = List<String>.of(paths);
  return paths;
}

// ── fake BLE ─────────────────────────────────────────────────────────────

class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  Duration deleteAckDelay = const Duration(milliseconds: 5);
  Duration listPageDelay = const Duration(milliseconds: 5);
  void Function()? onListRequest;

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
      onListRequest?.call();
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
