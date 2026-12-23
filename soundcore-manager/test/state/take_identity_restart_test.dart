// Take identity across a real process restart.
//
// Every restart here is modelled the way the App actually restarts: the first
// `RecorderController` is disposed without a stop (a crash), a *brand-new*
// `TakeIdentityStore` loads the same journal file, and a *new*
// `RecorderController` owns a new `RealtimeBleStream` and a new fake link.
// Nothing is shared in memory, so an `append` can only be justified by the
// persisted identity (plus current device evidence).
//
// Matrix (numbers follow the take identity acceptance matrix):
//  ① App take crashed mid-take, device still reports the same file → append.
//  ② App take finalized, restart, same file id reused by a new take → fresh
//     and the old export is quarantined.
//  ③ A device-key take after a restart reuses the same file id → fresh
//     (no current-file proof) and never an auto-delete.
//  ⑤a Identity cannot be proven (corrupt journal) → fresh, and a later App
//     take's `done` still cannot write a device delete.
//  ⑤b A take restored from the journal never creates a delete candidate even
//     when its own `done` arrives.
//
// ④ (device-key pause/continue), ⑥ (old candidate vs. a reused id) and
// ⑦ (stopPlayback before reuse) are covered in
// `realtime_session_correlation_test.dart` and
// `device_delete_controller_test.dart`; ⑧ (the pre-1A07 stale tail) in
// `realtime_stream_test.dart`.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
import 'package:anker_recorder/state/device_delete_status.dart';
import 'package:anker_recorder/state/recorder_controller.dart';
import 'package:anker_recorder/state/take_identity.dart';
import 'package:anker_recorder/state/take_identity_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/app_test_root.dart';

late AppTestRoot _testRoot;
late File _journalFile;
late Directory _settingsDir;

const String _deviceId = 'DEV-A';

/// One 1A08 slice: 9-byte prefix + [seq u32][flags][TOC 0xbc][fill…].
Uint8List _sliceRaw(int seq, {int fill = 0x11}) {
  final raw = Uint8List(9 + 4 + 1 + 160);
  raw.setRange(9, 13, u32Le(seq));
  raw[13] = 0;
  raw[14] = 0xbc;
  for (var i = 15; i < raw.length; i++) {
    raw[i] = fill;
  }
  return raw;
}

DecodedPacket _packet(
  int cmdType,
  int cmdId, {
  List<int> payload = const [],
  Uint8List? raw,
}) =>
    DecodedPacket(
      raw: raw ?? Uint8List(0),
      statusByte: 1,
      cmdType: cmdType,
      cmdId: cmdId,
      payload: Uint8List.fromList(payload),
    );

bool _isCmd(List<int> frame, int type, int id) =>
    frame.length >= 7 && frame[5] == type && frame[6] == id;

int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

/// Fake link for one process. It answers the start probe, list requests and the
/// delete ACK the controller needs, and can hold a `1A/07` write open.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = <List<int>>[];

  bool connectedFlag = true;

  /// Set before the streams are closed. Every emit and every deferred
  /// `Timer.run` callback checks it: a `writeCommand` that was still queued
  /// when the controller disposed must never `add` to a closed controller
  /// (`Bad state: Cannot add new events after calling close`).
  bool _closed = false;

  /// `null` means "never answer getDeviceInfo".
  bool? deviceInfoRecording = false;

  /// 1B/0E inventory: file id → payload bytes. The trailer names the current
  /// transport file (that is the device evidence a restart may rely on).
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;

  final Map<int, Completer<void>> _startGates = <int, Completer<void>>{};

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

  void blockStartFor(int fileId) {
    _startGates[fileId] = Completer<void>();
  }

  void releaseStartFor(int fileId) {
    final gate = _startGates.remove(fileId);
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_isCmd(frame, 0x01, 0x01)) {
      final recording = deviceInfoRecording;
      if (recording != null) {
        Timer.run(() {
          if (_closed) return;
          emitDeviceInfo(recording);
        });
      }
      return;
    }
    if (_isCmd(frame, RxCmd.transportTypeAlt, RxCmd.fileListId)) {
      Timer.run(() {
        if (_closed) return;
        emitListPage();
      });
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.deleteId)) {
      Timer.run(() {
        if (_closed) return;
        emitDeleteAck();
      });
      return;
    }
    if (_isCmd(frame, RxCmd.transportType, RxCmd.fileHeadId)) {
      final gate = _startGates[_frameFileId(frame)];
      if (gate != null) await gate.future;
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  /// The only place packets enter the stream; a disposed fake is a no-op.
  void _emit(DecodedPacket packet) {
    if (_closed || _packets.isClosed) return;
    _packets.add(packet);
  }

  List<List<int>> startFramesFor(int fileId) => writes
      .where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == fileId,
      )
      .toList();

  List<List<int>> get deleteFrames => writes
      .where((f) => _isCmd(f, RxCmd.transportType, RxCmd.deleteId))
      .toList();

  int deleteCount(int fileId) =>
      writes.where((f) => _sameFrame(f, DeviceCommands.deleteFile(fileId))).length;

  bool _sameFrame(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void emitDeviceInfo(bool recording) {
    final raw = Uint8List(66);
    raw[9] = 0;
    raw[10] = 8;
    raw[11] = 1;
    raw[59] = recording ? 1 : 0;
    _emit(
      _packet(RxCmd.deviceInfoType, RxCmd.deviceInfoId, raw: raw),
    );
  }

  void emitRecordStatus(int fileId) => _emit(
    _packet(RxCmd.transportType, RxCmd.recordStatusId, payload: u32Le(fileId)),
  );

  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(
      _packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload),
    );
  }

  void emitSlice(int seq, {int fill = 0x11}) => _emit(
    _packet(RxCmd.transportType, RxCmd.fileSliceId, raw: _sliceRaw(seq, fill: fill)),
  );

  void emitFileDone() =>
      _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitDeleteAck() => _emit(
    _packet(RxCmd.transportType, RxCmd.deleteId),
  );

  /// A complete 1B/0E page with the current-transport trailer.
  void emitListPage() {
    final entries = listEntries;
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
    data.setUint32(offset, listCurrentFileId ?? 0, Endian.little);
    data.setUint32(offset + 4, listCurrentDuration ?? 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportTypeAlt,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }
}

int _fileIdCounter = 0;

/// A file id well after "now" so the RTC-compatibility gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 3000 + _fileIdCounter++;
}

ScannedDevice _device(String id) =>
    ScannedDevice(id: id, name: 'Recorder $id', rssi: -50);

File _export(int fileId) => File(_testRoot.exportPath(fileId));

List<File> _quarantinedFiles(int fileId) {
  final dir = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
  if (!dir.existsSync()) return const [];
  return dir
      .listSync()
      .whereType<File>()
      .where((file) {
        final name = p.basename(file.path);
        return name.startsWith('$fileId.quarantined-') &&
            !name.endsWith('.key.json');
      })
      .toList();
}

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

RecorderController _controller(_FakeBle ble, TakeIdentityStore store) {
  final controller = RecorderController(
    loadPersistedState: false,
    opusSampleProbe: (_) async => OpusSampleVerdict.ok,
    ble: ble,
    takeIdentityStore: store,
    deviceStartProbeTimeout: const Duration(milliseconds: 40),
    deviceDeleteFlushDelay: const Duration(milliseconds: 20),
    deviceDeleteRetryDelays: const [Duration(milliseconds: 60)],
    deviceDeleteAckQuietWindow: const Duration(milliseconds: 10),
    fileListQuietWindow: const Duration(milliseconds: 20),
    fileListPageTimeout: const Duration(milliseconds: 300),
    fileListRunTimeout: const Duration(milliseconds: 600),
  );
  // No device answers the ECDH handshake in these tests.
  controller.encryptReady = true;
  controller.connected = true;
  controller.phase = AppPhase.ready;
  controller.activeDevice = _device(_deviceId);
  return controller;
}

/// App start (`probe=false`) + 1A06 + [sequences].
Future<void> _beginAppTake(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  List<int> sequences = const [0],
  int fill = 0x11,
}) async {
  ble.deviceInfoRecording = false;
  expect(await c.startRecord(), isTrue);
  ble.emitRecordStatus(fileId);
  await _until(
    () => c.realtimeState.active && c.realtimeState.fileId == fileId,
    reason: 'realtime active for $fileId',
  );
  for (final seq in sequences) {
    ble.emitSlice(seq, fill: fill);
    await Future<void>.delayed(Duration.zero);
  }
  await _until(
    () => c.realtimeState.bytesReceived == sequences.length * 160,
    reason: 'bytes received for $fileId',
  );
  if (sequences.isNotEmpty) {
    await _expectFileLength(
      _export(fileId),
      sequences.length * 160,
      reason: 'bytes written to disk for $fileId',
    );
  }
}

/// App stop (`0x82 00`) → status 0 → 1A0A `done`.
Future<void> _finishAppTake(RecorderController c, _FakeBle ble) async {
  await c.stopRecord();
  ble.emitStatus(0);
  await _until(() => !c.recording, reason: 'device confirmed stop');
  ble.emitFileDone();
  await _until(
    () => !c.realtimeState.active && c.realtimeState.finalizeReason == 'done',
    reason: 'realtime done final',
  );
}

/// Disposes process 1 without a stop (the crash), after the journal is on disk.
Future<void> _crash(
  RecorderController c,
  TakeIdentityStore store,
  void Function() markDisposed,
) async {
  await store.flush();
  markDisposed();
  c.dispose();
  await store.close();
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

Future<void> _untilAsync(
  Future<bool> Function() predicate, {
  Duration timeout = const Duration(seconds: 2),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!await predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for ${reason ?? 'condition'}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

/// Waits until [file] exists and holds exactly [expected] bytes, then asserts.
///
/// `IOSink.add` queues the slice asynchronously: the in-memory
/// `bytesReceived` counter advances before the bytes reach the file, so a
/// direct `length()` read after a counter wait races the file write under
/// disk contention.
Future<void> _expectFileLength(
  File file,
  int expected, {
  String? reason,
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!(file.existsSync() && file.lengthSync() == expected)) {
    if (DateTime.now().isAfter(deadline)) {
      final actual = file.existsSync() ? '${file.lengthSync()} bytes' : 'missing';
      fail(
        '${reason ?? 'file length'}: expected $expected bytes in '
        '${p.basename(file.path)}, got $actual',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(await file.length(), expected, reason: reason);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    _testRoot = await installAppTestRoot('anker_take_restart_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp('anker_take_settings_');
    AppSettingsStore.debugFileOverride = File(
      p.join(_settingsDir.path, 'app_settings.json'),
    );
  });

  tearDownAll(() async {
    AppSettingsStore.debugFileOverride = null;
    try {
      await _settingsDir.delete(recursive: true);
    } catch (_) {}
    await removeAppTestRoot(_testRoot);
  });

  setUp(() async {
    if (await _journalFile.exists()) await _journalFile.delete();
    final bak = File('${_journalFile.path}.bak');
    if (await bak.exists()) await bak.delete();
    final quarantine = Directory(p.join(_testRoot.exportsDir.path, '.quarantine'));
    if (await quarantine.exists()) {
      await quarantine.delete(recursive: true);
    }
    if (await _testRoot.exportsDir.exists()) {
      for (final file in _testRoot.exportsDir.listSync().whereType<File>()) {
        await file.delete();
      }
    }
  });

  test('① a crashed App take resumes the same file after a restart', () async {
    final fileId = _newFileId();
    final store1 = _newStore();
    await store1.load();
    final ble1 = _FakeBle();
    final c1 = _controller(ble1, store1);
    var c1Disposed = false;
    addTearDown(() {
      if (!c1Disposed) {
        c1Disposed = true;
        c1.dispose();
      }
    });

    await _beginAppTake(c1, ble1, fileId: fileId, sequences: const [0, 1]);
    final takeToken = c1.realtimeState.takeToken;
    expect(takeToken, isNotNull);
    final path = _export(fileId);
    await _until(
      () => path.existsSync() && path.lengthSync() == 320,
      reason: 'the crashed take wrote two frames',
    );
    expect(
      store1.identityForFile(fileId)?.phase,
      TakePhase.live,
      reason: 'the journal names the live take',
    );
    // The live edge is persisted immediately; a process kill does not depend
    // on an explicit flush from the crash path.
    await _untilAsync(
      () async {
        try {
          final raw =
              jsonDecode(await _journalFile.readAsString()) as Map<String, dynamic>;
          final takes = raw['takes'] as List<dynamic>;
          return takes.any(
            (entry) =>
                entry is Map &&
                entry['token'] == takeToken &&
                entry['phase'] == 'live',
          );
        } catch (_) {
          return false;
        }
      },
      reason: 'the live identity is durable before the crash',
    );

    await _crash(c1, store1, () => c1Disposed = true);
    expect(await path.length(), 320);

    // A new process: a new store over the same journal file.
    final store2 = _newStore();
    await store2.load();
    expect(store2.loadFailed, isFalse);
    expect(store2.latestResumableAppTake()?.token, takeToken);
    final ble2 = _FakeBle();
    final c2 = _controller(ble2, store2);
    addTearDown(c2.dispose);
    // Let the constructor's journal load/restore settle before any device
    // evidence is delivered.
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // The device is still recording the same file. On a real reconnect this is
    // known from the current-transport field of the inventory.
    ble2.listEntries = {fileId: 320};
    ble2.listCurrentFileId = fileId;
    c2.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c2.refreshDeviceFiles();

    await _until(
      () => c2.realtimeState.active && c2.realtimeState.fileId == fileId,
      reason: 'the restarted process goes live for the same file',
    );
    expect(
      c2.realtimeState.takeToken,
      takeToken,
      reason: 'the persisted App token is reused, not re-minted',
    );
    expect(c2.realtimeState.resumedSession, isTrue);
    expect(c2.realtimeState.bytesReceived, 320);
    expect(c2.realtimeState.quarantinedPath, isNull);
    expect(
      _quarantinedFiles(fileId),
      isEmpty,
      reason: 'the same take must append, never quarantine',
    );
    expect(await path.length(), 320);

    ble2.emitSlice(2, fill: 0x33);
    await _until(
      () => c2.realtimeState.bytesReceived == 480,
      reason: 'the appended slice belongs to the same export',
    );
    await _expectFileLength(
      path,
      480,
      reason: 'the appended slice reached disk',
    );
    final bytes = await path.readAsBytes();
    expect(bytes.length, 480);
    for (var frame = 0; frame < 3; frame++) {
      final chunk = bytes.sublist(frame * 160, (frame + 1) * 160);
      expect(chunk.first, 0xbc, reason: 'frame $frame has the CELT TOC');
      expect(
        chunk.skip(1).every((value) => value == (frame < 2 ? 0x11 : 0x33)),
        isTrue,
        reason: frame < 2
            ? 'the crashed take keeps every byte'
            : 'the restarted take appends only its own bytes',
      );
    }
    expect(c2.realtimeState.resumedSession, isTrue);
  });

  test('② a finalized App take never appends after a restart', () async {
    final fileId = _newFileId();
    final store1 = _newStore();
    await store1.load();
    final ble1 = _FakeBle();
    final c1 = _controller(ble1, store1);
    var c1Disposed = false;
    addTearDown(() {
      if (!c1Disposed) {
        c1Disposed = true;
        c1.dispose();
      }
    });

    await _beginAppTake(c1, ble1, fileId: fileId, sequences: const [0, 1]);
    final oldToken = c1.realtimeState.takeToken;
    await _finishAppTake(c1, ble1);
    await _until(
      () => store1.identityForFile(fileId)?.phase == TakePhase.finalized,
      reason: 'the terminal identity is journaled',
    );
    await _crash(c1, store1, () => c1Disposed = true);

    final path = _export(fileId);
    expect(await path.length(), 320);

    // A new process. The finalized take is not resumable.
    final store2 = _newStore();
    await store2.load();
    expect(store2.latestResumableAppTake(), isNull);
    final ble2 = _FakeBle();
    final c2 = _controller(ble2, store2);
    addTearDown(c2.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // A *new* App take reuses the same device file id.
    ble2.deviceInfoRecording = false;
    expect(await c2.startRecord(), isTrue);
    ble2.emitRecordStatus(fileId);
    await _until(
      () => c2.realtimeState.active && c2.realtimeState.fileId == fileId,
      reason: 'the new take is live',
    );

    expect(c2.realtimeState.takeToken, isNot(oldToken));
    expect(
      c2.realtimeState.resumedSession,
      isFalse,
      reason: 'a terminal take can never be continued',
    );
    expect(c2.realtimeState.bytesReceived, 0);
    expect(c2.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(
      await quarantined.single.length(),
      320,
      reason: 'the old take keeps every byte in quarantine',
    );
    expect(await path.length(), 0, reason: 'the new take starts empty');

    ble2.emitSlice(0, fill: 0x22);
    await _until(() => c2.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
  });

  test('③ a device-key take after a restart reuses the id as fresh', () async {
    final fileId = _newFileId();
    final store1 = _newStore();
    await store1.load();
    final ble1 = _FakeBle();
    final c1 = _controller(ble1, store1);
    var c1Disposed = false;
    addTearDown(() {
      if (!c1Disposed) {
        c1Disposed = true;
        c1.dispose();
      }
    });

    await _beginAppTake(c1, ble1, fileId: fileId, sequences: const [0, 1]);
    await _until(() => _export(fileId).lengthSync() == 320);
    await _crash(c1, store1, () => c1Disposed = true);

    final store2 = _newStore();
    await store2.load();
    expect(store2.latestResumableAppTake(), isNotNull);
    final ble2 = _FakeBle();
    final c2 = _controller(ble2, store2);
    addTearDown(c2.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // The device key starts a take that happens to reuse the same file id. No
    // current-transport inventory proves it is the old take, so the restored
    // identity may not claim it.
    ble2.emitRecordStatus(fileId);
    await _until(
      () => c2.realtimeState.active && c2.realtimeState.fileId == fileId,
      reason: 'the device-key take is live',
    );
    final token = c2.realtimeState.takeToken;
    expect(token, isNotNull);
    expect(token! < 0, isTrue, reason: 'a device take uses a negative token');
    expect(c2.realtimeState.resumedSession, isFalse);
    expect(c2.realtimeState.bytesReceived, 0);
    expect(c2.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await _export(fileId).length(), 0);

    // It is not an App take, so its `done` can never justify a device delete.
    ble2.emitSlice(0, fill: 0x44);
    await _until(() => c2.realtimeState.bytesReceived == 160);
    ble2.emitStatus(0);
    await _until(() => !c2.recording, reason: 'device-key stop');
    ble2.emitFileDone();
    await _until(
      () => !c2.realtimeState.active,
      reason: 'the device-key stream finalizes',
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ble2.deleteFrames, isEmpty);
    expect(c2.pendingDeviceDeleteCount, 0);
    expect(c2.deviceDeleteStatusForFileId(fileId), isNull);
  });

  test('⑦ a cross-process device take never resumes a paused device row',
      () async {
    final fileId = _newFileId();
    final store1 = _newStore();
    await store1.load();
    final ble1 = _FakeBle();
    final c1 = _controller(ble1, store1);
    var c1Disposed = false;
    addTearDown(() {
      if (!c1Disposed) {
        c1Disposed = true;
        c1.dispose();
      }
    });

    // Process 1: a device-key take reaches live and writes two frames.
    ble1.emitRecordStatus(fileId);
    await _until(
      () => c1.realtimeState.active && c1.realtimeState.fileId == fileId,
      reason: 'the device take is live',
    );
    final token = c1.realtimeState.takeToken!;
    expect(token, lessThan(0));
    ble1.emitSlice(0, fill: 0x11);
    ble1.emitSlice(1, fill: 0x11);
    await _until(() => c1.realtimeState.bytesReceived == 320);
    await _until(() => _export(fileId).lengthSync() == 320);

    // Device-key long pause: 2 s claim confirmation + 2 s sink settle. The
    // journal keeps `paused` plus the live edge; unproven stays false.
    ble1.emitStatus(2);
    await _until(
      () => c1.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause is confirmed',
    );
    await _until(
      () => !c1.realtimeState.active &&
          c1.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle finalized the sink',
    );
    final paused = store1.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.liveObserved, isTrue);
    expect(paused.identityUnproven, isFalse);
    await _crash(c1, store1, () => c1Disposed = true);

    // Process 2 loads the paused device row but has no in-process live sink
    // and no App token: a new device-key take that reuses the id must open
    // fresh and quarantine the old bytes. `liveObserved` never crosses the
    // process boundary as a resume proof.
    final store2 = _newStore();
    await store2.load();
    expect(store2.identityForToken(token)?.phase, TakePhase.paused);
    expect(store2.latestResumableAppTake(), isNull);
    final ble2 = _FakeBle();
    final c2 = _controller(ble2, store2);
    addTearDown(c2.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    ble2.emitRecordStatus(fileId);
    await _until(
      () => c2.realtimeState.active && c2.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the new device take is live after the restart',
    );
    final token2 = c2.realtimeState.takeToken!;
    expect(token2, lessThan(0));
    expect(token2, isNot(token));
    expect(c2.realtimeState.resumedSession, isFalse);
    expect(c2.realtimeState.bytesReceived, 0);
    expect(c2.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await _export(fileId).length(), 0);

    ble2.emitSlice(0, fill: 0x44);
    await _until(() => c2.realtimeState.bytesReceived == 160);
    await _expectFileLength(_export(fileId), 160);
    expect(await quarantined.single.length(), 320);

    // The new device take is still never a delete candidate.
    ble2.emitStatus(0);
    await _until(() => !c2.recording, reason: 'device-key stop');
    ble2.emitFileDone();
    await _until(
      () => !c2.realtimeState.active,
      reason: 'the device-key stream finalizes',
    );
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(ble2.deleteFrames, isEmpty);
    expect(c2.pendingDeviceDeleteCount, 0);
    expect(c2.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('⑤a a corrupt journal opens fresh and blocks every device delete',
      () async {
    // A previous process left a damaged journal behind.
    await _journalFile.parent.create(recursive: true);
    await _journalFile.writeAsString('{"version": 1, "takes": [', flush: true);

    final store = _newStore();
    await store.load();
    expect(store.loadFailed, isTrue);
    expect(store.latestResumableAppTake(), isNull);

    final fileId = _newFileId();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    addTearDown(c.dispose);

    // An old export claims the same id. Without a trustworthy journal it can
    // only be quarantined, never appended.
    final path = _export(fileId);
    await path.parent.create(recursive: true);
    await path.writeAsBytes(List<int>.filled(320, 0x11));

    await _beginAppTake(c, ble, fileId: fileId, sequences: const [0]);
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 160);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(_quarantinedFiles(fileId), hasLength(1));

    // A perfect-looking take (App start/stop, exact local copy, manifest) must
    // still not delete: the journal that would prove ownership is unreadable.
    c.files = [
      OfflineFileEntry(
        fileId: fileId,
        sizeBytes: OfflineFileEntry.listUnitsPerFrame,
      ),
    ];
    await _finishAppTake(c, ble);
    await Future<void>.delayed(const Duration(milliseconds: 250));

    expect(
      ble.deleteFrames,
      isEmpty,
      reason: 'an unprovable identity can never write 1A/10',
    );
    expect(c.pendingDeviceDeleteCount, 0);
    expect(
      c.deviceDeleteStatusForFileId(fileId)?.reason,
      DeviceDeleteReason.fileIdReused,
    );
  });

  test('⑤b a restored take never creates a delete candidate', () async {
    final fileId = _newFileId();
    final store1 = _newStore();
    await store1.load();
    final ble1 = _FakeBle();
    final c1 = _controller(ble1, store1);
    var c1Disposed = false;
    addTearDown(() {
      if (!c1Disposed) {
        c1Disposed = true;
        c1.dispose();
      }
    });

    await _beginAppTake(c1, ble1, fileId: fileId, sequences: const [0, 1]);
    final takeToken = c1.realtimeState.takeToken;
    await _until(() => _export(fileId).lengthSync() == 320);
    await _crash(c1, store1, () => c1Disposed = true);

    final store2 = _newStore();
    await store2.load();
    expect(store2.latestResumableAppTake()?.token, takeToken);
    final ble2 = _FakeBle();
    final c2 = _controller(ble2, store2);
    addTearDown(c2.dispose);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Same device, same file: this is a legitimate append.
    ble2.listEntries = {fileId: 320};
    ble2.listCurrentFileId = fileId;
    c2.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c2.refreshDeviceFiles();
    await _until(
      () => c2.realtimeState.active && c2.realtimeState.fileId == fileId,
      reason: 'the restored take resumes',
    );
    expect(c2.realtimeState.takeToken, takeToken);

    ble2.emitSlice(2, fill: 0x55);
    await _until(() => c2.realtimeState.bytesReceived == 480);
    ble2.emitStatus(0, durationSec: 3);
    await _until(() => !c2.recording);
    ble2.emitFileDone();
    await _until(
      () => !c2.realtimeState.active && c2.realtimeState.finalizeReason == 'done',
      reason: 'the restored take ends with done',
    );
    await Future<void>.delayed(const Duration(milliseconds: 250));

    // The App never owned an `_AppTake` in this process; even a `done` with the
    // restored token must not become delete proof.
    expect(ble2.deleteFrames, isEmpty);
    expect(c2.pendingDeviceDeleteCount, 0);
    expect(c2.deviceDeleteStatusForFileId(fileId), isNull);
    await _expectFileLength(_export(fileId), 480);
  });

  test('⑥ a disposed fake link drops timers that were already queued',
      () async {
    final ble = _FakeBle()..deviceInfoRecording = true;
    final events = <DecodedPacket>[];
    final sub = ble.packets.listen(events.add);
    addTearDown(sub.cancel);
    addTearDown(ble.dispose);

    // The probe answer is deferred with Timer.run. Disposing before that timer
    // fires used to throw `Bad state: Cannot add new events after calling
    // close` from inside the timer callback (a zone-level uncaught error).
    await ble.writeCommand(DeviceCommands.getDeviceInfo());
    await ble.dispose();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(events, isEmpty,
        reason: 'a queued timer must not write a closed stream');

    // Direct emissions after dispose are no-ops, and dispose is idempotent.
    expect(() => ble.emitSlice(0), returnsNormally);
    expect(() => ble.emitListPage(), returnsNormally);
    await ble.dispose();
    expect(events, isEmpty);
  });
}
