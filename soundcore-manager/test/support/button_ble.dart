// Shared fake BLE link for the device-button tests.
//
// It implements only the paths those suites need: reply to a 1B/0E inventory
// (with the 8 B currentTransport trailer), ACK 1A/10 deletes and answer the
// start probe `device_info`. The real `RecorderController` / `RealtimeBleStream`
// / `DeviceDeletePolicy` are exercised on top of it; only the link is fake.

import 'dart:async';
import 'dart:typed_data';

import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_ble_service_base.dart';

/// A decoded Opus slice is fixed at 160 B; an inventory row counts 20 list
/// units per frame.
const int buttonFrameBytes = 160;

/// One 1B/0E reply page: entries + currentTransport trailer.
class ButtonListPage {
  const ButtonListPage({
    required this.entries,
    this.currentFileId,
    this.currentDuration,
  });

  final Map<int, int> entries;
  final int? currentFileId;
  final int? currentDuration;
}

/// A BLE stand-in whose pages can be staged and held on the wire.
class ButtonBle extends FakeBleServiceBase {
  final List<List<int>> writes = <List<int>>[];

  /// The 1B/0E reply used when no page was staged for the next request.
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;

  /// The start probe (`device_info`) answer: idle by default.
  bool probeRecording = false;

  /// When true, every 1B/0E reply is held until [releaseNextListPage]. Pages
  /// are paired with requests in request order via [stageListPage].
  bool holdListReplies = false;

  /// When true, the next `0x18/0x82 00` (App stop) write stays on the wire
  /// until [releaseStopCommand].
  ///
  /// Only the stop command is held: the start/pause payloads and every other
  /// command keep flowing. Frames enqueued behind it stay in the arbiter's
  /// FIFO, exactly like a slow platform write, so a status-1 notification can
  /// be delivered while `stopRecord` still awaits the stop command.
  bool holdStopWrites = false;

  /// Stop commands that took the hold path (`0x18/0x82 00` while
  /// [holdStopWrites] was true). The count is not decremented on release, so
  /// tests can still observe that the write did reach the platform wire.
  int heldStopWrites = 0;

  final List<ButtonListPage> _queuedPages = <ButtonListPage>[];
  final List<ButtonListPage> _heldPages = <ButtonListPage>[];

  Completer<void>? _stopWriteGate;
  Object? _heldStopError;

  bool _closed = false;

  /// Stages the reply for the next (or a later) inventory request.
  void stageListPage({
    required Map<int, int> entries,
    int? currentFileId,
    int? currentDuration,
  }) {
    _queuedPages.add(
      ButtonListPage(
        entries: Map<int, int>.from(entries),
        currentFileId: currentFileId,
        currentDuration: currentDuration,
      ),
    );
  }

  /// Inventory requests written but whose reply is still held.
  int get pendingListRequests => _heldPages.length;

  /// Releases the oldest held inventory page.
  void releaseNextListPage() {
    if (_heldPages.isEmpty) {
      fail('releaseNextListPage() without a held list page');
    }
    final spec = _heldPages.removeAt(0);
    // One turn later: the request's firstWriteDone is set after this beat, and
    // an eagerly delivered page is dropped as a previous-generation tail.
    Timer.run(() => _emitListPage(spec));
  }

  /// Releases the held `0x18/0x82 00` write. [failing] makes the platform
  /// write fail before the frame is acknowledged, modelling a stop command
  /// that never reached the device.
  void releaseStopCommand({bool failing = false, Object? error}) {
    if (heldStopWrites == 0 || _stopWriteGate == null) {
      fail('releaseStopCommand() without a held 0x18/0x82 00 write');
    }
    holdStopWrites = false;
    if (failing) {
      _heldStopError =
          error ?? StateError('injected stop-command write failure');
    }
    final gate = _stopWriteGate!;
    _stopWriteGate = null;
    gate.complete();
  }

  /// Stop commands written so far (`0x18/0x82` with payload `00`).
  int get stopRequests => writes.where(_isStopCommand).length;

  @override
  Stream<List<ScannedDevice>> get scanResults => const Stream.empty();

  @override
  Stream<String> get logs => const Stream.empty();

  /// The default auto-reply for every later 1B/0E request.
  void stageList({required int fileId, required int frames, int? duration}) {
    listEntries = {fileId: frames * OfflineFileEntry.listUnitsPerFrame};
    listCurrentFileId = fileId;
    listCurrentDuration = duration;
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (holdStopWrites && _isStopCommand(frame)) {
      heldStopWrites++;
      final gate = _stopWriteGate ??= Completer<void>();
      await gate.future;
      final error = _heldStopError;
      if (error != null) {
        _heldStopError = null;
        throw error;
      }
      return;
    }
    if (isCommand(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
      emitDeviceInfo(recording: probeRecording);
      return;
    }
    if (isCommand(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      final spec = _queuedPages.isNotEmpty
          ? _queuedPages.removeAt(0)
          : ButtonListPage(
              entries: Map<int, int>.from(listEntries),
              currentFileId: listCurrentFileId,
              currentDuration: listCurrentDuration,
            );
      if (holdListReplies) {
        _heldPages.add(spec);
      } else {
        Timer.run(() => _emitListPage(spec));
      }
      return;
    }
    if (isCommand(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed || packetController.isClosed) return;
        emitDeleteAck();
      });
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await packetController.close();
    await connectionController.close();
  }

  int get listRequests => writes
      .where((f) => isCommand(f, RxCmd.transportTypeAlt, RxCmd.fileListId))
      .length;

  List<List<int>> get transportStarts => writes
      .where((f) => isCommand(f, RxCmd.transportType, RxCmd.fileHeadId))
      .toList();

  /// Only realtimeFlag=1 1A/07 frames. [transportStarts] also contains the
  /// offline pulls (`realtimeFlag=0`); button tests must count only these.
  List<List<int>> get liveStarts => writes
      .where(
        (f) =>
            isCommand(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            f.length >= 18 &&
            (f[17] & 0xFF) == 1,
      )
      .toList();

  List<List<int>> get deleteFrames => writes
      .where((f) => isCommand(f, RxCmd.transportType, RxCmd.deleteId))
      .toList();

  /// 1A06: recording status with a file id.
  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  /// `0x18/0x82`: 0=stop (with optional duration), 1=start/resume, 2=pause.
  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        // Firmware 04.92 shape: 00 01 <duration u32 LE> 00 00 00 00.
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(_packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload));
  }

  void emitSlice(int seq, {int fill = 0xbc}) {
    final raw = Uint8List(9 + 4 + 1 + 160);
    raw.setRange(9, 13, u32Le(seq));
    raw[13] = 0;
    for (var i = 14; i < raw.length; i++) {
      raw[i] = i == 14 ? fill : 0;
    }
    _emit(_packet(RxCmd.transportType, RxCmd.fileSliceId, raw: raw));
  }

  void emitFileDone() => _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  /// 66 B device_info; `raw[59]` is the recording bit. The probe only accepts
  /// this complete frame.
  void emitDeviceInfo({required bool recording}) {
    final raw = Uint8List(66);
    raw[9] = 0; // connectStatus
    raw[10] = 8; // battery raw
    raw[11] = 1; // charging
    raw[59] = recording ? 1 : 0;
    _emit(_packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw));
  }

  /// An unsolicited 1A/0E single page (no 1B/0E request generation).
  ///
  /// It is `0x1A/0x0E` (transportType), not the request/reply `0x1B/0x0E`:
  /// it has no endTime and its entry is 8 B (fileId + size).
  void emitSinglePage({
    required int fileId,
    required int frames,
    int? duration,
  }) {
    final data = ByteData(2 + 8 + 8);
    data.setUint16(0, 1, Endian.little);
    data.setUint32(2, fileId, Endian.little);
    data.setUint32(
      6,
      frames * OfflineFileEntry.listUnitsPerFrame,
      Endian.little,
    );
    data.setUint32(10, fileId, Endian.little);
    data.setUint32(14, duration ?? 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportType,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  void emitDeleteAck() => _emit(_packet(RxCmd.transportType, RxCmd.deleteId));

  /// A full 1B/0E page: entries (12 B each) + currentTransport trailer (8 B).
  void _emitListPage(ButtonListPage spec) {
    if (_closed || packetController.isClosed) return;
    packetController.add(
      DecodedPacket(
        raw: Uint8List(0),
        statusByte: 1,
        cmdType: RxCmd.transportTypeAlt,
        cmdId: RxCmd.fileListId,
        payload: _pageBytes(
          entries: spec.entries,
          currentFileId: spec.currentFileId,
          currentDuration: spec.currentDuration,
        ),
      ),
    );
  }

  Uint8List _pageBytes({
    required Map<int, int> entries,
    required int? currentFileId,
    required int? currentDuration,
  }) {
    final data = ByteData(2 + entries.length * 12 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.key + 1, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    data.setUint32(offset, currentFileId ?? 0, Endian.little);
    data.setUint32(offset + 4, currentDuration ?? 0, Endian.little);
    return data.buffer.asUint8List();
  }

  void _emit(DecodedPacket packet) {
    if (_closed || packetController.isClosed) return;
    packetController.add(packet);
  }
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  Uint8List? raw,
  List<int> payload = const [],
}) => DecodedPacket(
  raw: raw ?? Uint8List(0),
  statusByte: 1,
  cmdType: cmdType,
  cmdId: cmdId,
  payload: payload is Uint8List ? payload : Uint8List.fromList(payload),
);

bool isCommand(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

/// The App stop command: type 0x18, id 0x82, payload `00` (frame[9] is the
/// first payload byte; frame[7..8] are the length).
bool _isStopCommand(List<int> frame) =>
    isCommand(frame, RxCmd.audioType, RxCmd.audioControlId) &&
    frame.length > 9 &&
    (frame[9] & 0xFF) == 0;

int startFileId(List<int> frame) => readU32Le(Uint8List.fromList(frame), 13);

int startRealtimeFlag(List<int> frame) => frame[17] & 0xFF;
