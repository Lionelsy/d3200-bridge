// A paused take is still an *active* recording.
//
// The device keeps the take open while paused, so its local mirror must stay
// locked against delete/download/export/local-delete/playback/share, and a
// background auto-transfer must never open (and truncate) the mirror.
//
// No device, socket or bridge is touched: `_FakeBle` replaces BleService and
// the real `RealtimeBleStream` is driven with synthetic 1A06/1A08/1A0A frames,
// so the same controller path that runs on hardware decides the locks.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/realtime_stream.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/menu_bar_snapshot.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';
import '../support/fake_ble_service_base.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  late _FakeBle ble;
  late RecorderController c;

  late Directory settingsDir;

  setUpAll(() async {
    settingsDir = await Directory.systemTemp.createTemp(
      'paused_take_settings_',
    );
    AppSettingsStore.debugFileOverride = File(
      p.join(settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await settingsDir.delete(recursive: true);
    } catch (_) {}
  });

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('paused_take_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    ble = _FakeBle();
    c =
        RecorderController(
            loadPersistedState: false,
            opusSampleProbe: (_) async => OpusSampleVerdict.ok,
            ble: ble,
            deviceStartProbeTimeout: const Duration(milliseconds: 40),
            deviceDeleteFlushDelay: const Duration(milliseconds: 20),
            deviceDeleteRetryDelays: const [
              Duration(milliseconds: 60),
              Duration(milliseconds: 60),
              Duration(milliseconds: 60),
              Duration(milliseconds: 60),
            ],
            deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
            fileListQuietWindow: const Duration(milliseconds: 20),
          )
          ..connected = true
          ..encryptReady = true
          ..phase = AppPhase.ready;
  });

  tearDown(() async {
    c.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    try {
      await directory.delete(recursive: true);
    } catch (_) {}
  });

  test(
    'pause → 2 s idle finalize keeps the take locked for every entry point',
    () async {
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);

      expect(c.recordingPaused, isTrue, reason: 'the take is still paused');
      expect(
        c.realtimeState.active,
        isFalse,
        reason: 'the 2 s idle finalize must have detached the stream',
      );
      expect(c.fileProcessingBusy, isTrue);
      final ref = c.currentRecordingReference!;
      expect(ref.fileId, fileId);
      final view = c.recordingView(ref);
      expect(view.paused, isTrue);
      expect(
        view.audioLocked,
        isTrue,
        reason: 'a paused current take stays audio-locked',
      );
      expect(
        c.canDeleteDeviceFile(fileId),
        isFalse,
        reason: 'a bound paused take locks its own row',
      );
      final snapshot = MenuBarSnapshot.fromController(c);
      expect(snapshot.paused, isTrue);
      expect(snapshot.canStart, isFalse);
      expect(snapshot.stateLabel, '已暂停');

      final path = c.localPathFor(fileId);
      expect(path, isNotNull, reason: 'the live mirror was registered');
      expect(File(path!).lengthSync(), 480);

      // 1. single device delete
      final delete = await c.deleteDeviceFileConfirmed(fileId);
      expect(delete.deleted, isFalse);
      expect(delete.failure, DeviceDeleteFailure.locked);
      expect(c.errorMessage, '录音保存后再删除');

      // 2. batch device delete (only the paused id)
      c.selectedFileIds
        ..clear()
        ..add(fileId);
      c.selecting = true;
      final batch = await c.deleteSelectedDeviceFilesConfirmed();
      expect(batch.deleted, 0);
      expect(batch.failed, [fileId]);
      expect(batch.results.single.failure, DeviceDeleteFailure.locked);
      expect(c.errorMessage, '录音保存后再删除');
      expect(c.selectedFileIds, {
        fileId,
      }, reason: 'a locked id stays selected for a later retry');
      expect(c.selecting, isTrue);

      // 3. on-demand BLE download
      await c.downloadFileOverBle(
        OfflineFileEntry(fileId: fileId, sizeBytes: 60),
      );
      expect(c.errorMessage, '录音保存后再下载');
      expect(c.downloadingFileId, isNull);

      // 4. Wi-Fi export
      final endpoint = await c.beginWifiExport();
      expect(endpoint, isNull);
      expect(c.errorMessage, '录音保存后再导出');
      expect(c.isWifiExportSession, isFalse);

      // 5. local delete
      final local = await c.deleteLocalExports([path]);
      expect(local.deleted, 0);
      expect(local.failed, hasLength(1));
      expect(local.failed.single, contains('录音保存后再删除'));
      expect(c.errorMessage, '录音保存后再删除');
      expect(File(path).existsSync(), isTrue);

      // 6. playback and share
      await c.playExported(path, fileId: fileId);
      expect(c.playingPath, isNull);
      expect(c.errorMessage, '录音保存后即可播放');
      await expectLater(
        c.prepareLocalSharePaths([path]),
        throwsA(isA<StateError>()),
      );
      // Share resolves through getTemporaryDirectory (the mocked path),
      // not a shared systemTemp/AnkerRecorder tree.
      expect(
        p.isWithin(directory.path, (await appTestShareDir()).path),
        isTrue,
        reason: 'share sidecars belong under the mocked temporary directory',
      );

      // 7. The paused take is never auto-deleted.
      expect(c.pendingDeviceDeleteCount, 0);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(ble.deleteFrames, isEmpty, reason: '0 次 1A/10');
    },
  );

  test('status 0 with a duration clears the paused state (B)', () async {
    final fileId = _newFileId();
    await _beginPausedTake(c, ble, fileId);
    expect(c.recordingPaused, isTrue);

    // Drop and reconnect without answering device_info: the wire status is
    // reset to 0 while the device still owns the paused take.
    ble.connectedFlag = false;
    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'disconnected');
    ble.connectedFlag = true;
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnected');
    expect(
      c.recordingPaused,
      isTrue,
      reason: 'the pause survives the link drop',
    );
    // A stale cached device-info bit and a device list entry the finalize
    // should make visible again.
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
    final listsBefore = ble.listRequests;
    // The stop hint is observed synchronously; the list refresh that follows
    // may replace `statusMessage` before an awaiting assertion looks at it.
    final statusMessages = <String>[];
    c.addListener(() {
      final message = c.statusMessage;
      if (message != null) statusMessages.add(message);
    });

    // Feishu stop frame: 00 01 <duration u32 LE> 00 00 00 00.
    ble.emitStopStatusWithDuration(42);
    await _until(
      () => !c.recordingPaused,
      reason: 'status 0 must clear the paused take',
    );

    expect(c.recording, isFalse);
    expect(
      statusMessages.any((message) => message.contains('42s')),
      isTrue,
      reason: 'the stop duration hint must be shown at least once',
    );
    expect(
      c.info?.recording,
      isFalse,
      reason: 'the cached device-info recording bit must be cleared',
    );
    // The finalized take must be requested into `files` (Files tab + auto-fetch
    // bail on info.recording), not left invisible behind the duplicate-frame
    // early return.
    await _until(
      () => ble.listRequests > listsBefore,
      reason: 'status 0 must request a fresh file list',
    );
    await _until(
      () => c.files.any((entry) => entry.fileId == fileId),
      reason: 'the finalized take appears in the device inventory',
    );
    await _until(
      () => c.phase != AppPhase.busy,
      reason: 'the list refresh must not leave the menu busy',
    );
    final snapshot = MenuBarSnapshot.fromController(c);
    expect(snapshot.paused, isFalse);
    expect(snapshot.canStart, isTrue);
    expect(snapshot.stateLabel, isNot('已暂停'));
    expect(c.pendingDeviceDeleteCount, 0);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
  });

  test('duration-less status 0 after a reconnect clears paused and refreshes '
      'the list', () async {
    final fileId = _newFileId();
    await _beginPausedTake(c, ble, fileId);
    expect(c.recordingPaused, isTrue);

    ble.connectedFlag = false;
    ble.emitConnection(false);
    await _until(() => !c.connected, reason: 'disconnected');
    ble.connectedFlag = true;
    ble.emitConnection(true);
    await _until(() => c.connected, reason: 'reconnected');
    expect(
      c.recordingPaused,
      isTrue,
      reason: 'the pause survives the link drop',
    );

    // Firmware 04.92 can send a bare `0x18/0x82 00`; the App's own
    // lost-notification fallback does the same. `_recordWireStatus` is 0
    // after the reconnect, so this used to be swallowed as a no-op.
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    ble.deviceFiles[fileId] = 3 * OfflineFileEntry.listUnitsPerFrame;
    final listsBefore = ble.listRequests;
    ble.emitStatus(0);
    await _until(
      () => !c.recordingPaused,
      reason: 'a duration-less status 0 must also clear the paused take',
    );

    expect(c.recording, isFalse);
    expect(c.info?.recording, isFalse);
    expect(
      MenuBarSnapshot.fromController(c).paused,
      isFalse,
      reason: 'the paused lock must clear even without a duration',
    );
    expect(MenuBarSnapshot.fromController(c).stateLabel, isNot('已暂停'));
    await _until(
      () => ble.listRequests > listsBefore,
      reason: 'status 0 must request a fresh file list',
    );
    await _until(
      () => c.files.any((entry) => entry.fileId == fileId),
      reason: 'the finalized take appears in the device inventory',
    );
    await _until(
      () => c.phase != AppPhase.busy,
      reason: 'the list refresh must not leave the menu busy',
    );
    final snapshot = MenuBarSnapshot.fromController(c);
    expect(snapshot.paused, isFalse);
    expect(snapshot.canStart, isTrue);
    expect(snapshot.stateLabel, isNot('已暂停'));
    expect(c.pendingDeviceDeleteCount, 0);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
  });

  test('a paused take is invisible to the background auto-transfer', () async {
    final fileId = _newFileId();
    await _beginPausedTake(c, ble, fileId);
    final path = c.localPathFor(fileId)!;
    expect(File(path).lengthSync(), 480);

    // The device claims 200 ms while the local mirror holds 480 B = 60 ms, so
    // `_completeLocalExportIds` would judge it missing without the guard.
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await c.listFiles();
    ble.emitListPage({fileId: 200});
    await _until(() => c.files.isNotEmpty, reason: 'device list applied');
    await Future<void>.delayed(const Duration(milliseconds: 350));

    expect(ble.pullRequests, isEmpty, reason: 'no 1A/07 pull was sent');
    expect(c.autoTransferActive, isFalse);
    expect(
      File(path).lengthSync(),
      480,
      reason: 'a pull would have truncated the mirror via openWrite()',
    );
    expect(c.statusMessage ?? '', isNot(startsWith('自动传输')));
    expect(c.errorMessage ?? '', isNot(contains('自动传输失败')));
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test(
    'a paused take refuses the BLE batch download before any 1A/07',
    () async {
      final fileId = _newFileId();
      await _beginPausedTake(c, ble, fileId);
      c.files = [_entry(fileId)];
      expect(c.recordingPaused, isTrue);

      final outcome = await c.downloadFilesOverBle([fileId]);
      expect(ble.pullRequests, isEmpty, reason: 'no 1A/07 pull while paused');
      expect(outcome.downloaded, 0);
      expect(outcome.remainingIds, [fileId]);
      expect(c.errorMessage, '录音保存后再下载');
      expect(c.batchProgress, isNull);
      expect(c.bleBatchDownloadActive, isFalse);

      // The Wi-Fi export opens a SoftAP and drops BLE: it must stay closed too.
      final endpoint = await c.beginWifiExport();
      expect(endpoint, isNull);
      expect(c.errorMessage, '录音保存后再导出');
    },
  );

  test('a paused take without a bound fileId locks every device row', () async {
    final otherId = _newFileId();
    ble.deviceInfoRecording = false;
    await c.startRecord();
    // No 1A06/1A08 arrives, so the take has no server file yet; the device may
    // still list the open take under an id the App cannot associate with it.
    expect(c.recording, isTrue);
    expect(c.currentRecordingReference!.fileId, isNull);
    expect(c.currentRecordingReference!.path, isNull);

    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'paused before binding');
    expect(c.currentRecordingReference!.fileId, isNull);
    expect(c.currentRecordingReference!.path, isNull);

    ble.deviceFiles[otherId] = 60;
    c.files = [_entry(otherId)];

    final single = await c.deleteDeviceFileConfirmed(otherId);
    expect(single.deleted, isFalse);
    expect(single.failure, DeviceDeleteFailure.locked);
    expect(c.errorMessage, '录音保存后再删除');

    c.selectedFileIds
      ..clear()
      ..add(otherId);
    c.selecting = true;
    final batch = await c.deleteSelectedDeviceFilesConfirmed();
    expect(batch.deleted, 0);
    expect(batch.failed, [otherId]);
    expect(batch.results.single.failure, DeviceDeleteFailure.locked);
    // Let the app-start auto-realtime list request finish before teardown.
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'an unbound paused take must never send 1A/10 for any row',
    );
  });

  test('batch delete refuses every row while the take is paused', () async {
    final lockedId = _newFileId();
    final otherId = _newFileId();
    expect(lockedId, isNot(otherId));

    await c.startRecord();
    expect(ble.startCalls, 1);
    // Bind the current session to the device file without opening a real sink.
    c.handleRealtimeStateForTesting(
      RealtimeStreamState(active: false, fileId: lockedId),
    );
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'paused');

    ble.deviceFiles[lockedId] = 60;
    ble.deviceFiles[otherId] = 60;
    // The App start arms an `autoRealtime` inventory request whose (pre-take,
    // empty) page is published when it arrives. Wait for that page and for the
    // controller to finish publishing it, otherwise the late empty inventory
    // overwrites the rows seeded below.
    await _until(
      () => ble.listPagesEmitted > 0,
      reason: 'app-start inventory answered',
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    c.files = [_entry(lockedId), _entry(otherId)];
    c.selectedFileIds
      ..clear()
      ..addAll([lockedId, otherId]);
    c.selecting = true;

    final outcome = await c.deleteSelectedDeviceFilesConfirmed();

    // A paused take closes the whole batch, including rows that are not
    // bound to the take. Single-row deletion keeps its per-row behaviour.
    final expectedFailed = [lockedId, otherId]..sort();
    expect(outcome.deleted, 0);
    expect(outcome.failed, expectedFailed);
    final results = {
      for (final result in outcome.results) result.fileId: result,
    };
    for (final id in expectedFailed) {
      expect(results[id]!.deleted, isFalse);
      expect(results[id]!.failure, DeviceDeleteFailure.locked);
    }
    expect(ble.deleteTargets, isEmpty, reason: 'no 1A/10 while paused');
    expect(c.errorMessage, '录音保存后再删除');
    expect(c.selectedFileIds, {lockedId, otherId});
    expect(c.selecting, isTrue);
    expect(c.files.map((f) => f.fileId), containsAll([lockedId, otherId]));
  });
}

// ── take helpers ─────────────────────────────────────────────────────────

/// App start → 1A06 → 3 slices → pause → status 2 → 2 s idle finalize.
Future<void> _beginPausedTake(
  RecorderController c,
  _FakeBle ble,
  int fileId,
) async {
  ble.deviceInfoRecording = false;
  await c.startRecord();
  expect(ble.startCalls, 1, reason: 'App start after a clean probe');
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime stream for $fileId',
  );
  for (final seq in const [0, 1, 2]) {
    ble.emitSlice(seq);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == 480,
    reason: 'bytesReceived == 480',
  );
  await c.pauseRecord();
  ble.emitStatus(2);
  await _until(() => c.recordingPaused, reason: 'paused');
  // `onRecordingStopped` finalizes after a hard-coded 2 s idle settle. A
  // status-2 pause must finalize with the pause reason, not the generic
  // stop reason used for real stops/recovery failures.
  await _until(
    () =>
        !c.realtimeState.active &&
        c.realtimeState.finalizeReason == 'recording_paused',
    timeout: const Duration(seconds: 6),
    reason: 'realtime pause finalize',
  );
}

int _idCounter = 0;

/// A fileId well after "now" so the §2.3 timestamp gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _idCounter++;
}

OfflineFileEntry _entry(int fileId) => OfflineFileEntry(
  fileId: fileId,
  sizeBytes: 3 * OfflineFileEntry.listUnitsPerFrame,
);

Future<void> _until(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 3),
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

// ── fake BLE ─────────────────────────────────────────────────────────────

class _FakeBle extends FakeBleServiceBase {
  final List<List<int>> writes = [];
  final Map<int, int> deviceFiles = {};
  bool? deviceInfoRecording = false;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_sameFrame(frame, DeviceCommands.getDeviceInfo())) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        // The probe is armed only after this write completes.
        Timer.run(() => emitDeviceInfo(recording));
      }
      return;
    }
    if (_isListRequest(frame)) {
      final snapshot = Map<int, int>.of(deviceFiles);
      Future<void>.delayed(const Duration(milliseconds: 5), () {
        if (connectedFlag) emitListPage(snapshot);
      });
      return;
    }
    if (_isDelete(frame)) {
      final id = _deleteFileId(frame);
      Future<void>.delayed(const Duration(milliseconds: 5), () {
        if (!connectedFlag) return;
        deviceFiles.remove(id);
        emitDeleteAck(success: true);
      });
    }
  }

  @override
  Future<void> stopScan() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> dispose() async {
    await packetController.close();
    await connectionController.close();
  }

  int get startCalls =>
      writes.where((f) => _sameFrame(f, DeviceCommands.startRecord())).length;

  List<List<int>> get deleteFrames => writes.where(_isDelete).toList();

  int get listRequests => writes.where(_isListRequest).length;

  List<int> get deleteTargets => deleteFrames.map(_deleteFileId).toList();

  /// `1A/07` requests with realtimeFlag 0 (BleFilePull), i.e. not the live
  /// stream's own re-arm requests.
  List<List<int>> get pullRequests => writes
      .where(
        (frame) =>
            frame.length >= 18 &&
            frame[5] == 0x1A &&
            frame[6] == 0x07 &&
            frame[17] == 0,
      )
      .toList();

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x01,
        cmdId: 0x01,
        payload: Uint8List(0),
      ),
    );
  }

  void emitRecordStatus(int fileId) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x06,
        payload: u32Le(fileId),
      ),
    );
  }

  void emitStatus(int status) {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: Uint8List.fromList([status]),
      ),
    );
  }

  /// Firmware 04.92 stop frame: `00 01 <duration u32 LE> 00 00 00 00`.
  void emitStopStatusWithDuration(int durationSec) {
    final payload = Uint8List(10);
    payload[0] = 0;
    payload[1] = 1;
    payload.setRange(2, 6, u32Le(durationSec));
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x18,
        cmdId: 0x82,
        payload: payload,
      ),
    );
  }

  void emitFileDone() {
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x0A,
        payload: Uint8List(0),
      ),
    );
  }

  /// One 1A08 slice frame: 9-byte prefix + [seq u32][flags][160 B payload].
  void emitSlice(int seq) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    for (var i = 14; i < raw.length; i++) {
      raw[i] = i == 14 ? 0xbc : 0;
    }
    packetController.add(
      DecodedPacket(
        raw: raw,
        statusByte: 1,
        cmdType: 0x1A,
        cmdId: 0x08,
        payload: Uint8List(0),
      ),
    );
  }

  /// Pages handed to the controller. Tests that seed `files` manually wait for
  /// the App-start inventory to be answered first, so a late empty page cannot
  /// overwrite the seeded rows.
  int listPagesEmitted = 0;

  void emitListPage(Map<int, int> entries) {
    listPagesEmitted++;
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
}

bool _isListRequest(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1B && frame[6] == 0x0E;

bool _isDelete(List<int> frame) =>
    frame.length >= 7 && frame[5] == 0x1A && frame[6] == 0x10;

int _deleteFileId(List<int> frame) =>
    frame[9] | (frame[10] << 8) | (frame[11] << 16) | (frame[12] << 24);

bool _sameFrame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
