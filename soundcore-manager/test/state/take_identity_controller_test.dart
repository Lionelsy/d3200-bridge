// Take identity at the controller boundary.
//
// The pure policy/store rules live in `take_identity_test.dart`; the
// process-restart matrix lives in `take_identity_restart_test.dart`. This file
// drives a real `RecorderController` + `RealtimeBleStream` with a fake BLE
// link and pins the behaviours that only the controller can show:
//
//  ① device-key pause over 2 s → continue the same file:
//     a continuous/growing transport duration appends, a duration that moved
//     backwards opens fresh (old bytes quarantined);
//  ② a late active slice after `paused`/`finalized` may not write `live` back
//     into the journal (the store's phase high-water mark is the gate);
//  ④ the device starts recording between the idle probe and `01`: no App
//     token / `_AppTake` is created and the device take is never deleted;
//  ⑤ a file id that already existed in the pre-start inventory (in memory or
//     only in the journal) never appends to the old export;
//  ⑦ a new App take never inherits the previous take's advisory transport
//     duration (a late list page may re-seed it after the previous stop), so
//     the new take's real duration and explicit resume are not vetoed;
//  ⑦b a late list that lands *after* `01` and before the first take-B frame
//     cannot bind the new take's pause identity to take A's file/duration;
//  ⑧ a device `status 2` pause settle keeps the journal `paused` instead of
//     promoting it to the terminal `superseded` phase; a real stop is still
//     terminal;
//  ① a shorter new take appends across a device-key pause/continue (the old
//     take's larger duration is not a "moved backwards" conflict);
//  ② an explicit App resume is not vetoed by the previous take's duration when
//     a late list re-seeds it while the new take is live;
//  ③ a device take that reached live appends across a long pause when the
//     device still reports the same file (`liveObserved` + current report),
//     while a pre-live pause stays fresh + quarantine; an App take
//     keeps appending across a device-key pause/continue;
//  ④ a real stop then a new take on the same file id opens fresh (the old
//     terminal identity is never resumed), for App and device takes;
//  ⑤ `0`/`null` transport durations mean "unknown" at every layer.
//  ⑥ A device take paused *before its first live edge* (a held/slow
//     file-key session) journals `identityUnproven` and can never append a
//     same-id export, whether the continue arrives after the 2 s settle
//     (long pause) or before it but with the start still not live (short
//     pause). An App take keeps appending across a device-key short pause and
//     an explicit long-pause resume, and a real stop still opens fresh.
//  ⑦ An explicit user resume of a proven device take appends but stays
//     device-owned (negative token, no delete); a pre-live pause stays
//     fail-closed.
//  The device-key cold-start arm and the live-evidence latch must not
//     change the existing identity decisions — a 1A06 device take keeps its
//     own token/file/duration, a stopped cold take never consumes its old
//     inventory as a kick, and an App take keeps its identity, duration and
//     pause/resume append rule.
//
// Every wait is a polling `_until` over fake packets; no wall-clock guess.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:anker_recorder/audio/opus_sample_probe.dart';
import 'package:anker_recorder/ble/ble_service.dart';
import 'package:anker_recorder/protocol/commands.dart';
import 'package:anker_recorder/protocol/frame.dart';
import 'package:anker_recorder/protocol/models.dart';
import 'package:anker_recorder/state/app_settings_store.dart';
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

bool _isStartRecord(List<int> frame) {
  final command = DeviceCommands.startRecord();
  if (frame.length != command.length) return false;
  for (var i = 0; i < frame.length; i++) {
    if (frame[i] != command[i]) return false;
  }
  return true;
}

int _frameFileId(List<int> frame) =>
    frame.length < 17 ? -1 : readU32Le(frame, 13);

/// Fake link for one process. It answers the start probe, the end-time list
/// request and the delete ACK, and can hold a `1A/07` write open.
class _FakeBle extends BleService {
  final _packets = StreamController<DecodedPacket>.broadcast();
  final _connection = StreamController<bool>.broadcast();
  final List<List<int>> writes = <List<int>>[];

  bool connectedFlag = true;

  /// `null` means "never answer getDeviceInfo".
  bool? deviceInfoRecording = false;

  /// 1B/0E inventory: file id → list units. The trailer names the current
  /// transport file and duration (the evidence a pause/resume may rely on).
  Map<int, int> listEntries = <int, int>{};
  int? listCurrentFileId;
  int? listCurrentDuration;

  final Map<int, Completer<void>> _startGates = <int, Completer<void>>{};
  final Map<int, Completer<void>> _startEntered = <int, Completer<void>>{};
  bool _closed = false;

  /// When true, the next 1B/0E page is built from the current staging and held
  /// until [releaseHeldListResponse]. This models a `status0` inventory whose
  /// request was sent by the previous take but whose page is delivered only
  /// after the next take's `01`.
  bool holdNextListResponse = false;
  Completer<void>? heldListCaptured;
  Completer<void>? heldListDelivered;
  Completer<void>? _heldListGate;
  Uint8List? _heldListPage;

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
    _startEntered[fileId] = Completer<void>();
  }

  bool startBlockedFor(int fileId) =>
      _startEntered[fileId]?.isCompleted ?? false;

  void releaseStartFor(int fileId) {
    final gate = _startGates.remove(fileId);
    if (gate != null && !gate.isCompleted) gate.complete();
  }

  @override
  Future<void> writeCommand(List<int> frame) async {
    if (_closed) return;
    if (!connectedFlag) throw StateError('未连接');
    writes.add(List<int>.from(frame));
    if (_isCmd(frame, RxCmd.deviceInfoType, RxCmd.deviceInfoId)) {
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
      final page = _listPageBytes();
      if (holdNextListResponse) {
        holdNextListResponse = false;
        _heldListPage = page;
        _heldListGate = Completer<void>();
        final captured = heldListCaptured;
        if (captured != null && !captured.isCompleted) captured.complete();
        unawaited(_emitHeldListPage());
      } else {
        Timer.run(() {
          if (_closed) return;
          _emitListPageBytes(page);
        });
      }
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
      final fileId = _frameFileId(frame);
      final gate = _startGates[fileId];
      if (gate != null) {
        final entered = _startEntered[fileId];
        if (entered != null && !entered.isCompleted) entered.complete();
        await gate.future;
      }
      // A real device answers a 1A/07 start with a 1A/07 head. Emit the short
      // (no-key) head synchronously before this write future completes, so its
      // stream delivery is queued before the live state is published. Deferring
      // it with Timer.run lets an overdue polling timer observe `active` and
      // emit the first slice before the head clears the boundary under CPU
      // load, dropping that slice as pre-head stale tail.
      if (!_closed) emitShortHead(fileId);
    }
  }

  @override
  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    await _packets.close();
    await _connection.close();
  }

  void _emit(DecodedPacket packet) {
    if (_closed || _packets.isClosed) return;
    _packets.add(packet);
  }

  int get startCount => writes.where(_isStartRecord).length;

  int get listRequestCount => writes
      .where((f) => _isCmd(f, RxCmd.transportTypeAlt, RxCmd.fileListId))
      .length;

  int liveStartWriteCount(int fileId) => writes
      .where(
        (f) =>
            _isCmd(f, RxCmd.transportType, RxCmd.fileHeadId) &&
            _frameFileId(f) == fileId,
      )
      .length;

  List<List<int>> get deleteFrames =>
      writes.where((f) => _isCmd(f, RxCmd.transportType, RxCmd.deleteId)).toList();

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
        _packet(
          RxCmd.transportType,
          RxCmd.recordStatusId,
          payload: u32Le(fileId),
        ),
      );

  /// A short (no-key) `1A/07` head: transport boundary with the id at offset 9.
  void emitShortHead(int fileId) {
    final raw = Uint8List(13);
    raw.setRange(9, 13, u32Le(fileId));
    _emit(
      _packet(
        RxCmd.transportType,
        RxCmd.fileHeadId,
        raw: raw,
      ),
    );
  }

  /// `0x18/0x82` status: `0` stop (with an optional duration), `1` start,
  /// `2` pause. The frame never carries a file id.
  void emitStatus(int status, {int? durationSec}) {
    final payload = durationSec == null
        ? <int>[status]
        : <int>[status, 0x01, ...u32Le(durationSec), 0, 0, 0];
    _emit(
      _packet(RxCmd.audioType, RxCmd.audioControlId, payload: payload),
    );
  }

  void emitSlice(int seq, {int fill = 0x11}) => _emit(
        _packet(
          RxCmd.transportType,
          RxCmd.fileSliceId,
          raw: _sliceRaw(seq, fill: fill),
        ),
      );

  void emitFileDone() =>
      _emit(_packet(RxCmd.transportType, RxCmd.fileDoneId));

  void emitDeleteAck() =>
      _emit(_packet(RxCmd.transportType, RxCmd.deleteId));

  /// A complete 1B/0E page with the current-transport trailer.
  Uint8List _listPageBytes() {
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
    return data.buffer.asUint8List();
  }

  void _emitListPageBytes(Uint8List payload) => _emit(
        _packet(
          RxCmd.transportTypeAlt,
          RxCmd.fileListId,
          payload: payload,
        ),
      );

  void emitListPage() => _emitListPageBytes(_listPageBytes());

  /// An unsolicited `1A/0E` single page (no request generation).
  ///
  /// It uses 8 B entries (fileId + size) and the current-transport trailer,
  /// unlike the requested `1B/0E` page whose entries also carry an end time.
  void emitLegacyListPage() {
    final entries = listEntries;
    final data = ByteData(2 + entries.length * 8 + 8);
    data.setUint16(0, entries.length, Endian.little);
    var offset = 2;
    for (final entry in entries.entries) {
      data.setUint32(offset, entry.key, Endian.little);
      offset += 4;
      data.setUint32(offset, entry.value, Endian.little);
      offset += 4;
    }
    data.setUint32(offset, listCurrentFileId ?? 0, Endian.little);
    data.setUint32(offset + 4, listCurrentDuration ?? 0, Endian.little);
    _emit(
      _packet(
        RxCmd.transportType,
        RxCmd.fileListId,
        payload: data.buffer.asUint8List(),
      ),
    );
  }

  Future<void> _emitHeldListPage() async {
    final gate = _heldListGate;
    final page = _heldListPage;
    if (gate == null || page == null) return;
    await gate.future;
    _heldListGate = null;
    _heldListPage = null;
    if (_closed) return;
    _emitListPageBytes(page);
    final delivered = heldListDelivered;
    if (delivered != null && !delivered.isCompleted) delivered.complete();
  }

  /// Releases the page captured by [holdNextListResponse].
  void releaseHeldListResponse() {
    final gate = _heldListGate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }
}

/// A journal whose `flush()` can be held open, modelling the disk write that
/// sits between the `preparing` write-ahead record and `0x18/82 01`.
class _GatedStore extends TakeIdentityStore {
  _GatedStore({super.debugFile});

  bool armed = false;
  final Completer<void> entered = Completer<void>();
  Completer<void>? _gate;

  @override
  Future<void> flush() async {
    if (armed) {
      armed = false;
      _gate = Completer<void>();
      if (!entered.isCompleted) entered.complete();
      await _gate!.future;
    }
    await super.flush();
  }

  void release() {
    final gate = _gate;
    if (gate != null && !gate.isCompleted) gate.complete();
  }
}

int _fileIdCounter = 0;

/// A file id well after "now" so the RTC-compatibility gate can pass.
int _newFileId() {
  final seconds =
      DateTime.now().add(const Duration(minutes: 5)).millisecondsSinceEpoch ~/
      1000;
  return seconds + 4000 + _fileIdCounter++;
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

OfflineFileEntry _entry(int fileId, {required int frames}) => OfflineFileEntry(
      fileId: fileId,
      sizeBytes: frames * OfflineFileEntry.listUnitsPerFrame,
    );

TakeIdentityStore _newStore() {
  final store = TakeIdentityStore(debugFile: _journalFile);
  addTearDown(store.close);
  return store;
}

RecorderController _controller(
  _FakeBle ble,
  TakeIdentityStore store, {
  bool loadPersistedState = false,
}) {
  final controller = RecorderController(
    loadPersistedState: loadPersistedState,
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
  // The fake link answers a background pull's `1A/07` head but never streams
  // its slices/done. A complete inventory for an old take (whose staged list
  // `sizeBytes` need not match the small local export) would arm the 200 ms
  // auto-transfer pass; the resulting hung `BleFilePull` then races the next
  // take's start under load. These tests exercise take identity, not
  // background catch-up, so keep automatic transfer out of their harness.
  // Live auto-list arming (`_maybeStartAutoRealtime`) does not read this flag.
  controller.autoRealtime = false;
  addTearDown(controller.dispose);
  return controller;
}

/// App start (`probe=false`) + 1A06 + [sequences].
Future<int> _beginAppTake(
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
  final token = c.realtimeState.takeToken;
  expect(token, isNotNull, reason: 'the live session carries a take token');
  return token!;
}

/// Stages the next inventory answer. Call this *before* `emitStatus(1)`: the
/// status frame itself arms an autoRealtime list, and that generation must not
/// answer with the previous duration.
void _stageList(
  _FakeBle ble, {
  required int fileId,
  required int sizeBytes,
  required int? duration,
}) {
  ble.listEntries = {fileId: sizeBytes};
  ble.listCurrentFileId = fileId;
  ble.listCurrentDuration = duration;
}

/// Publishes one inventory generation and waits until the controller used it.
///
/// `refreshDeviceFiles` coalesces with an in-flight generation; an earlier
/// (empty) autoRealtime list could win the race, so retry until the page is
/// visible in `files`.
Future<void> _reportList(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  required int sizeBytes,
  required int? duration,
}) async {
  for (var attempt = 0; attempt < 4; attempt++) {
    _stageList(ble, fileId: fileId, sizeBytes: sizeBytes, duration: duration);
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c.refreshDeviceFiles();
    if (c.files.any((entry) => entry.fileId == fileId)) return;
    await Future<void>.delayed(const Duration(milliseconds: 40));
  }
  fail('the inventory never published $fileId');
}

/// Publishes a list page whose current-transport trailer names [fileId], while
/// suppressing the list's live-start kick ([_kickRealtimeFromFileList]).
///
/// That kick is a separate, known adjacent issue: a late status-0 page can open
/// a background fresh session for the old file. The identity regressions below
/// are about the trailer's identity write, so this helper keeps the controller
/// looking idle for the duration of the page and restores the cached bits
/// afterwards.
Future<void> _reportLateTransportPage(
  RecorderController c,
  _FakeBle ble, {
  required int fileId,
  required int sizeBytes,
  required int? duration,
}) async {
  final wasRecording = c.recording;
  final wasInfo = c.info;
  c.recording = false;
  c.info = DeviceInfoModel(recording: false, recordingKnown: true);
  try {
    _stageList(ble, fileId: fileId, sizeBytes: sizeBytes, duration: duration);
    await c.refreshDeviceFiles();
    await _until(
      () => c.files.any((entry) => entry.fileId == fileId),
      reason: 'the late inventory for $fileId landed',
    );
  } finally {
    c.recording = wasRecording;
    c.info = wasInfo;
  }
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

/// Emits a status frame and waits for the autoRealtime list request it arms.
///
/// A fixed sleep here lets the page response race the explicit refresh below
/// when the machine is loaded; waiting for the request on the wire is
/// deterministic.
Future<void> _emitStatusAndAwaitAutoList(
  _FakeBle ble,
  int status, {
  String? reason,
}) async {
  final before = ble.listRequestCount;
  ble.emitStatus(status);
  await _until(
    () => ble.listRequestCount > before,
    timeout: const Duration(seconds: 8),
    reason: reason ?? 'status $status arms its autoRealtime list request',
  );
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
    _testRoot = await installAppTestRoot('anker_take_controller_');
    _journalFile = File(
      p.join(_testRoot.root.path, 'AnkerRecorder', 'take_identity.json'),
    );
    _settingsDir = await Directory.systemTemp.createTemp('anker_take_ctl_settings_');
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
    // The production-default controllers below (`loadPersistedState: true`)
    // read this file. Auto-delete must stay off so a test take can never arm a
    // device delete; the destructive flag defaults to true otherwise. Automatic
    // transfer stays off here too so a persisted controller cannot re-enable
    // the background pull this identity harness deliberately leaves dormant.
    await AppSettingsStore.save(
      const AppSettings(
        autoRealtime: false,
        autoDeleteDeviceRecordings: false,
      ),
    );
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

  test('① a >2 s device-key pause then continue appends on a growing duration',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _until(() => path.existsSync() && path.lengthSync() == 320,
        reason: 'the first two frames are written');

    // The pause value must come from an inventory generation: the journal
    // stores `currentTransportDuration` as an advisory fact.
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    expect(c.realtimeState.active, isTrue);

    // Device key pause: the App did not ask for it, so the frame is only a
    // claim until 2 s of silence confirm it.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the 2 s pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the sink',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.transportDurationMs, 40);

    // Device key continue. The same file is reported and the duration grew
    // across the pause (40 → 41): this must append. Stage the inventory
    // *before* the status frame: it arms its own list generation.
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 41);
    await _emitStatusAndAwaitAutoList(ble, 1);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 41);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the continued take is live again',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileId), isEmpty);
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.paused,
      reason: 'the live edge after the resume may not move the journal back',
    );

    ble.emitSlice(2, fill: 0x33);
    await _until(
      () => c.realtimeState.bytesReceived == 480,
      reason: 'the continued slice is appended',
    );
    await _expectFileLength(
      path,
      480,
      reason: 'the continued slice reached disk',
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
            ? 'the paused take keeps every byte'
            : 'the continued take appends only its own bytes',
      );
    }

    // Cleanup: a device stop of the continued take is never an App delete.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('① a duration that moved backwards after the pause opens fresh',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _until(() => path.existsSync() && path.lengthSync() == 320);

    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'pause claim confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'long pause finalized',
    );
    expect(store.identityForToken(token)!.phase, TakePhase.paused);
    expect(store.identityForToken(token)!.transportDurationMs, 40);

    // The device reports the same file but a *smaller* duration (40 → 39):
    // the counter moved backwards, so the append can no longer be proven.
    // Stage it before the status frame, which arms its own list request.
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 39);
    await _emitStatusAndAwaitAutoList(ble, 1);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 39);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the fresh session is live for the reused id',
    );
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(c.realtimeState.identityUnproven, isTrue,
        reason: 'the fresh open may never be resume/delete proof');
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320,
        reason: 'the old take keeps every byte in quarantine');
    expect(await path.length(), 0, reason: 'the fresh session starts empty');
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.superseded,
      reason: 'an unprovable fresh start retires the old App token',
    );
    expect(store.latestResumableAppTake(), isNull);

    ble.emitSlice(0, fill: 0x22);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    expect(await quarantined.single.length(), 320,
        reason: 'the fresh append never touches the quarantined bytes');

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('① a second inventory page while the fresh start is in flight is a '
      'no-op', () async {
    // The unproven fresh start retires the App token after its request was
    // queued. A second list response arriving in that window used to queue a
    // duplicate start for the same file: the runner then superseded and
    // quarantined the sink the first attempt had just opened.
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _expectFileLength(path, 320, reason: 'the first take wrote 320 bytes');

    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the first sink',
    );
    expect(store.identityForToken(token)!.phase, TakePhase.paused);

    final startsBefore = ble.liveStartWriteCount(fileId);
    ble.blockStartFor(fileId);
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 39);
    await _emitStatusAndAwaitAutoList(ble, 1);
    await _until(
      () => ble.startBlockedFor(fileId),
      timeout: const Duration(seconds: 8),
      reason: 'the fresh 1A/07 start is held on the wire',
    );
    expect(ble.liveStartWriteCount(fileId), startsBefore + 1);

    // Another inventory page naming the same file arrives while the
    // retired-token start is still in flight. It must not queue another start.
    // The `1A/0E` page is delivered directly so it does not wait behind the
    // held `1A/07` on the serial wire.
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 39);
    ble.emitLegacyListPage();
    await Future<void>.delayed(Duration.zero);
    expect(
      c.liveStartRunnerIdleForTesting,
      isFalse,
      reason: 'the held start attempt still owns the runner',
    );

    ble.releaseStartFor(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the held fresh start goes live',
    );
    await _until(
      () => c.liveStartRunnerIdleForTesting,
      timeout: const Duration(seconds: 8),
      reason: 'the live-start runner settled',
    );
    expect(
      ble.liveStartWriteCount(fileId),
      startsBefore + 1,
      reason: 'the overlapping page must not queue a second 1A/07 start',
    );
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.identityUnproven, isTrue);
    expect(_quarantinedFiles(fileId), hasLength(1));
    expect(await path.length(), 0, reason: 'the fresh session starts empty');
    expect(store.identityForToken(token)!.phase, TakePhase.superseded);

    ble.emitSlice(0, fill: 0x22);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    expect(_quarantinedFiles(fileId).single.lengthSync(), 320);

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('① a zeroed/unknown duration is not a reset and still appends',
      () async {
    // Production contract (take_identity.dart `_knownDuration`): `null` and
    // `0` both mean "unknown", because a missing list field parses as 0. Only
    // a *known* backwards move is a conflict. This pins that boundary; the
    // hardware question (does the firmware actually zero the counter?) is a
    // separate real-device item.
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0],
    );
    final path = _export(fileId);
    await _until(() => path.existsSync() && path.lengthSync() == 160);

    await _reportList(c, ble, fileId: fileId, sizeBytes: 160, duration: 40);
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'pause claim confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'long pause finalized',
    );

    _stageList(ble, fileId: fileId, sizeBytes: 160, duration: 0);
    await _emitStatusAndAwaitAutoList(ble, 1);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 160, duration: 0);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the continued take is live',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 160);
    expect(_quarantinedFiles(fileId), isEmpty);
    expect(store.identityForToken(token)!.phase, TakePhase.paused);

    ble.emitSlice(1, fill: 0x44);
    await _until(() => c.realtimeState.bytesReceived == 320);
    await _expectFileLength(path, 320);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('② a late live slice cannot move a paused identity back to live',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );

    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'paused');
    expect(store.identityForToken(token)!.phase, TakePhase.paused);

    // The pause settle timer has not fired yet, so the sink still accepts a
    // late slice and publishes an active/live state. The journal write that
    // edge triggers must be rejected by the store's phase high-water mark.
    ble.emitSlice(2);
    await _until(
      () => c.realtimeState.bytesReceived == 480,
      reason: 'the late slice is written to the paused sink',
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.paused,
      reason: 'a late active slice may not overwrite paused with live',
    );
    expect(store.identityForToken(token)!.canResume, isTrue);

    // Cleanup: the App stop is a terminal write and a later `done` must not
    // resurrect the token either.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    expect(store.identityForToken(token)!.phase, TakePhase.finalized);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(store.identityForToken(token)!.phase, TakePhase.finalized);
  });

  test('② a late live slice cannot resurrect a finalized identity', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device confirmed stop');
    expect(store.identityForToken(token)!.phase, TakePhase.finalized);
    expect(store.identityForToken(token)!.canResume, isFalse);

    // Status 0 finalized the journal while the stream is still active (the
    // 1A0A has not arrived). Its tail slices publish `live` again; the store
    // must keep `finalized`.
    ble.emitSlice(2);
    await _until(
      () => c.realtimeState.bytesReceived == 480,
      reason: 'the tail slice is written before the done',
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.finalized,
      reason: 'a late active slice may not overwrite finalized with live',
    );

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.finalized,
      reason: 'the done supplement (exact path) keeps the terminal phase',
    );
    expect(
      store.identityForToken(token)!.canResume,
      isFalse,
      reason: 'even a terminal supplement never makes the take resumable',
    );
  });

  test('④ a device take that starts before 01 aborts the App start', () async {
    final fileId = _newFileId();
    final store = _GatedStore(debugFile: _journalFile);
    await store.load();
    addTearDown(store.close);
    final ble = _FakeBle();
    final c = _controller(ble, store);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Hold the `preparing` flush open: this is the last await between the
    // idle probe and `0x18/82 01`.
    store.armed = true;
    final start = c.startRecord();
    await _until(
      () => store.entered.isCompleted,
      timeout: const Duration(seconds: 2),
      reason: 'the preparing journal flush is in flight',
    );

    // The device (button or another host) starts recording in that window.
    ble.emitStatus(1);
    await _until(() => c.recording, reason: 'the device take is recording');
    store.release();

    expect(await start, isFalse, reason: 'the idle proof was lost');
    expect(ble.startCount, 0, reason: 'no 0x18/82 01 may be written');
    expect(
      store.takes.where((take) => take.token > 0),
      isEmpty,
      reason: 'no App token / _AppTake was created',
    );
    final preparing = store.takes.where((take) => take.token == 0).toList();
    expect(preparing, hasLength(1));
    expect(
      preparing.single.phase,
      TakePhase.superseded,
      reason: 'the preparation never became a take',
    );

    // The device take streams the file. The App never owned it, so even a
    // complete local mirror plus an App-issued stop and a perfect 1A0A must
    // not create a delete intent.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'the device take streams the file',
    );
    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);
    c.files = [_entry(fileId, frames: 2)];
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 250));

    expect(ble.deleteFrames, isEmpty);
    expect(ble.deleteCount(fileId), 0);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('⑤ a pre-start id in the live take never appends to the old export',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);

    // The inventory already contains this id before the App presses start.
    final path = _export(fileId);
    await path.parent.create(recursive: true);
    await path.writeAsBytes(Uint8List.fromList(List<int>.filled(320, 0x11)));
    c.files = [_entry(fileId, frames: 2)];

    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'the announced pre-start file streams',
    );

    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(c.realtimeState.identityUnproven, isTrue,
        reason: 'a pre-start id cannot prove this take owns the new export');
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await path.length(), 0);

    ble.emitSlice(0, fill: 0x55);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);

    // The App take exists but is not this background file's owner: the realtime
    // token is negative and a `done` can never justify a delete.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
    await _expectFileLength(path, 160);
    expect(await quarantined.single.length(), 320);
  });

  test('⑤ a journal-only pre-start id blocks a provable pause resume', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final now = DateTime.now();
    final start = now.subtract(const Duration(minutes: 2));
    final token = start.millisecondsSinceEpoch;
    // An earlier row proves the id predated the take; the paused row itself
    // has an empty snapshot (the shape the store must repair by unioning).
    store.record(
      TakeIdentity(
        token: token - 1,
        fileId: fileId,
        owner: TakeOwner.app,
        phase: TakePhase.superseded,
        startedAt: start.subtract(const Duration(minutes: 5)),
        updatedAt: start.subtract(const Duration(minutes: 4)),
        deviceSerial: _deviceId,
        preStartIds: {fileId},
      ),
    );
    store.record(
      TakeIdentity(
        token: token,
        fileId: fileId,
        owner: TakeOwner.app,
        phase: TakePhase.paused,
        startedAt: start,
        updatedAt: start.add(const Duration(seconds: 1)),
        deviceSerial: _deviceId,
        transportDurationMs: 40,
      ),
    );
    await store.flush();
    expect(store.latestResumableAppTake()?.token, token);
    expect(store.wasPreStartId(fileId), isTrue);

    final path = _export(fileId);
    await path.parent.create(recursive: true);
    await path.writeAsBytes(Uint8List.fromList(List<int>.filled(320, 0x11)));

    final ble = _FakeBle();
    final c = _controller(ble, store);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Without the pre-start gate this is the textbook provable resume: the
    // same app token, the same device, the device reports the file, duration
    // unchanged. The id was in the pre-start inventory, so it must be fresh.
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      reason: 'the live start opens the reused id',
    );
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(c.realtimeState.identityUnproven, isTrue,
        reason: 'a pre-start id cannot prove this take owns the new export');
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await path.length(), 0);
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.superseded,
      reason: 'the unprovable App identity is retired, not reused',
    );
    expect(store.latestResumableAppTake(), isNull);

    ble.emitSlice(0, fill: 0x66);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);

    // The stream token is a background token; the device `done` cannot delete.
    ble.emitStatus(0);
    await _until(() => !c.realtimeState.active || c.realtimeState.fileId == null);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  });

  test('⑦ a new take never inherits the previous take transport duration',
      () async {
    final fileA = _newFileId();
    final fileB = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileA,
      sequences: const [0, 1],
    );
    final pathA = _export(fileA);
    await _until(
      () => pathA.existsSync() && pathA.lengthSync() == 320,
      reason: 'take A wrote two frames',
    );

    // Take A reports a long current-transport duration and ends with a real
    // App stop. Its token is terminal before take B starts.
    _stageList(ble, fileId: fileA, sizeBytes: 320, duration: 120);
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c.refreshDeviceFiles();
    expect(store.identityForToken(tokenA)!.phase, TakePhase.live);
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // A late `status0` inventory still names A as the current transport; its
    // trailer is the only source of `_currentTransportDuration`. Let one
    // generation land after the stop: this is what used to re-seed A's value
    // for the next take (the file id alone was cleared, the duration was not).
    _stageList(ble, fileId: fileA, sizeBytes: 320, duration: 120);
    await c.refreshDeviceFiles();

    // Clear A's staged inventory before B starts: B's start arms an
    // autoRealtime list request, and a stale "A is current" page must not
    // kick A over the new take.
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;

    // Take B starts through the App boundary.
    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    final starting = store.takes
        .where((take) => take.token > 0 && take.phase == TakePhase.starting)
        .toList();
    expect(starting, hasLength(1), reason: 'only take B is starting');
    expect(
      starting.single.transportDurationMs,
      isNull,
      reason: 'a starting identity has no current-transport observation yet',
    );

    ble.emitRecordStatus(fileB);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileB,
      timeout: const Duration(seconds: 8),
      reason: 'take B is live',
    );
    final tokenB = c.realtimeState.takeToken!;
    expect(tokenB, isNot(tokenA));
    ble.emitSlice(0);
    await _until(() => c.realtimeState.bytesReceived == 160);
    expect(
      store.identityForToken(tokenB)!.transportDurationMs,
      isNull,
      reason: 'the live edge may not pick up take A duration',
    );

    // B's real duration is 2. It must stay 2: a leaked 120 would become this
    // token's permanent max and later veto the explicit resume below.
    await _reportList(c, ble, fileId: fileB, sizeBytes: 160, duration: 2);
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'take B paused');
    expect(store.identityForToken(tokenB)!.phase, TakePhase.paused);
    expect(store.identityForToken(tokenB)!.transportDurationMs, 2);
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the sink',
    );
    expect(store.identityForToken(tokenB)!.phase, TakePhase.paused);
    expect(store.identityForToken(tokenB)!.transportDurationMs, 2);

    // Explicit resume of the same take. With the inherited 120 this was a
    // "duration moved backwards" veto: fresh + quarantine + retired token.
    _stageList(ble, fileId: fileB, sizeBytes: 160, duration: 2);
    await c.resumeRecord();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileB,
      timeout: const Duration(seconds: 8),
      reason: 'the explicit resume reopens file B',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 160);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileB), isEmpty);
    expect(
      store.identityForToken(tokenB)!.phase,
      TakePhase.paused,
      reason: 'the resumed live edge keeps the paused high-water mark',
    );

    ble.emitSlice(1, fill: 0x22);
    await _until(
      () => c.realtimeState.bytesReceived == 320,
      reason: 'the resumed slice is appended',
    );
    await _expectFileLength(_export(fileB), 320);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty, reason: 'auto-delete is off');
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('⑦ a zero duration is journaled as unknown, never as 0', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);
    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0],
    );
    await _until(
      () => _export(fileId).existsSync() && _export(fileId).lengthSync() == 160,
    );

    // A missing `currentTransportDuration` parses as 0. The identity journal
    // must store "unknown" (`null`), not a real zero that could later look
    // like a backwards move.
    _stageList(ble, fileId: fileId, sizeBytes: 160, duration: 0);
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    await c.refreshDeviceFiles();

    await c.pauseRecord();
    await _until(() => c.recordingPaused, reason: 'paused');
    expect(store.identityForToken(token)!.phase, TakePhase.paused);
    expect(
      store.identityForToken(token)!.transportDurationMs,
      isNull,
      reason: 'null and 0 are both unknown and persist as null',
    );

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
  });

  test('⑧ a device pause settle stays paused; a real stop is terminal',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Device key starts the take; the App never sent `0x18/82 01`.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the device take is live',
    );
    final token = c.realtimeState.takeToken!;
    expect(token, lessThan(0), reason: 'a device take has a negative token');
    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);

    // `status 2` is confirmed after the pause-claim window; the stream's own
    // 2 s settle then finalizes the sink. The journal must keep `paused` and
    // must not promote it to the terminal `superseded` phase.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle finalized the sink',
    );
    expect(c.realtimeState.finalizeReason, 'recording_paused');
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.paused,
      reason: 'a pause settle is not a take boundary',
    );

    // A real device stop still writes the terminal phase. The store keeps it
    // even though the identity was already `paused`.
    ble.emitStatus(0);
    await _until(
      () => store.identityForToken(token)?.phase == TakePhase.finalized,
      reason: 'a real device stop is terminal',
    );
    expect(store.identityForToken(token)!.canResume, isFalse);
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('① a shorter new take appends across a device-key pause/continue',
      () async {
    final fileA = _newFileId();
    final fileB = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A is longer (120) and ends with a real App stop, so its advisory
    // duration is terminal before take B begins.
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileA,
      sequences: const [0, 1],
    );
    await _until(
      () => _export(fileA).existsSync() && _export(fileA).lengthSync() == 320,
      reason: 'take A wrote two frames',
    );
    await _reportList(c, ble, fileId: fileA, sizeBytes: 320, duration: 120);
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // Take B is *shorter* (40) than A. If A's duration leaked into B, B's own
    // 40 would look like a backwards move and the pause/continue would have to
    // open fresh. Clear A's staged inventory first: B's start arms an
    // autoRealtime list, and a stale "A is current" page must not kick A over
    // the new take.
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    final tokenB = await _beginAppTake(
      c,
      ble,
      fileId: fileB,
      sequences: const [0],
    );
    expect(tokenB, isNot(tokenA));
    await _until(
      () => _export(fileB).existsSync() && _export(fileB).lengthSync() == 160,
      reason: 'take B wrote its first frame',
    );
    await _reportList(c, ble, fileId: fileB, sizeBytes: 160, duration: 40);

    // Device-key pause: status 2 is only a claim for 2 s, then the stream's own
    // 2 s settle finalizes the sink. The App never asked for this pause.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the sink',
    );
    final paused = store.identityForToken(tokenB)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.fileId, fileB);
    expect(
      paused.transportDurationMs,
      40,
      reason: 'take B keeps its own duration; take A 120 must not leak in',
    );

    // Device-key continue on the *same* file; the duration grew 40 -> 41, which
    // is the expected pause/resume shape and must append.
    _stageList(ble, fileId: fileB, sizeBytes: 160, duration: 41);
    await _emitStatusAndAwaitAutoList(ble, 1);
    await _reportList(c, ble, fileId: fileB, sizeBytes: 160, duration: 41);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileB,
      timeout: const Duration(seconds: 8),
      reason: 'the device-key continue is live again',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 160);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileB), isEmpty);
    expect(store.identityForToken(tokenB)!.phase, TakePhase.paused);
    expect(
      store.identityForToken(tokenB)!.transportDurationMs,
      isNot(120),
      reason: 'the live edge never replaces B duration with A 120',
    );

    ble.emitSlice(1, fill: 0x33);
    await _until(
      () => c.realtimeState.bytesReceived == 320,
      reason: 'the continued slice is appended',
    );
    await _expectFileLength(
      _export(fileB),
      320,
      reason: 'the continued slice reached disk',
    );
    final bytes = await _export(fileB).readAsBytes();
    expect(bytes.length, 320);
    expect(bytes.sublist(0, 160).first, 0xbc);
    expect(
      bytes.sublist(0, 160).skip(1).every((value) => value == 0x11),
      isTrue,
      reason: 'the paused take keeps every byte',
    );
    expect(bytes.sublist(160).first, 0xbc);
    expect(
      bytes.sublist(160).skip(1).every((value) => value == 0x33),
      isTrue,
      reason: 'the continued take appends only its own bytes',
    );

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('② an explicit App resume is not vetoed by the previous take duration',
      () async {
    final fileA = _newFileId();
    final fileB = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A reports 120 and ends terminally.
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileA,
      sequences: const [0, 1],
    );
    await _until(
      () => _export(fileA).existsSync() && _export(fileA).lengthSync() == 320,
      reason: 'take A wrote two frames',
    );
    await _reportList(c, ble, fileId: fileA, sizeBytes: 320, duration: 120);
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // Take B is live with its own, much smaller, duration. Clear A's staged
    // inventory first so B's start-armed autoRealtime list cannot kick A over
    // the new take.
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    final tokenB = await _beginAppTake(
      c,
      ble,
      fileId: fileB,
      sequences: const [0, 1],
    );
    expect(tokenB, isNot(tokenA));
    await _reportList(c, ble, fileId: fileB, sizeBytes: 320, duration: 40);

    // A late status-0 inventory still names A (120) and lands while B is
    // live. This used to attach A's duration (and file id) to B's paused
    // identity. The page is injected without its live-start kick (see
    // [_reportLateTransportPage]); that adjacent background-start issue is
    // tracked separately. The take-fit gate rejects the page before
    // it can become B's transport observation, so B keeps its own 40.
    await _reportLateTransportPage(
      c,
      ble,
      fileId: fileA,
      sizeBytes: 320,
      duration: 120,
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));

    // Device-key pause on B. B's own 40 is the only duration the pause write
    // may see; A's 120 must never replace it.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the sink',
    );
    final paused = store.identityForToken(tokenB)!;
    expect(paused.phase, TakePhase.paused);
    expect(
      paused.fileId,
      fileB,
      reason: 'the pause names B own file, not the late A transport report',
    );
    expect(
      paused.transportDurationMs,
      40,
      reason: 'B keeps its own 40; the late A page never becomes its duration',
    );
    expect(paused.identityUnproven, isFalse);

    // Explicit App resume. With 120 inherited this was a backwards move
    // (41 < 120): fresh + quarantine + retired token. It must append.
    _stageList(ble, fileId: fileB, sizeBytes: 320, duration: 41);
    await c.resumeRecord();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileB,
      timeout: const Duration(seconds: 8),
      reason: 'the explicit resume reopens file B',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileB), isEmpty);
    expect(store.identityForToken(tokenB)!.phase, TakePhase.paused);
    expect(
      store.identityForToken(tokenB)!.transportDurationMs,
      isNot(120),
      reason: 'the resume neither inherits nor keeps A duration',
    );

    ble.emitSlice(2, fill: 0x44);
    await _until(
      () => c.realtimeState.bytesReceived == 480,
      reason: 'the resumed slice is appended',
    );
    await _expectFileLength(_export(fileB), 480);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('① a device take that reached live appends after a >2 s pause',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // The device key starts the take; the App never sends 01 and never gets an
    // _AppTake. The first live edge proves this take's own fresh/live
    // boundary — never App ownership, a delete candidate or a resume token.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the device take is live',
    );
    final token = c.realtimeState.takeToken;
    expect(token, isNotNull);
    expect(token!, lessThan(0), reason: 'device takes use the negative namespace');
    expect(
      c.realtimeState.identityUnproven,
      isFalse,
      reason: 'the live edge proves this take boundary, not App ownership',
    );
    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    final live = store.identityForToken(token)!;
    expect(live.phase, TakePhase.live);
    expect(live.liveObserved, isTrue);
    expect(live.identityUnproven, isFalse);

    // Long device-key pause: claim confirmed after 2 s, then a 2 s sink settle.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle finalized the sink',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.fileId, fileId);
    expect(paused.transportDurationMs, 40);
    expect(paused.liveObserved, isTrue,
        reason: 'the journal keeps the live edge across the pause');
    expect(paused.identityUnproven, isFalse);
    expect(
      paused.canResume,
      isFalse,
      reason: 'a proven device take still never becomes an App resume token',
    );

    // The device continues the same file after the sink is gone. The journal
    // proved this take reached live, and the device still reports this exact
    // file with a growing duration (40 -> 41): append the old export.
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 41);
    await _emitStatusAndAwaitAutoList(ble, 1);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 41);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the continued take is live',
    );
    expect(c.realtimeState.resumedSession, isTrue,
        reason: 'a proven device take continues the same export');
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.takeToken, token,
        reason: 'the continue never mints a second identity');
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(c.realtimeState.identityUnproven, isFalse);
    expect(_quarantinedFiles(fileId), isEmpty,
        reason: 'the old export is appended, never quarantined');
    final afterResume = store.identityForToken(token)!;
    expect(afterResume.phase, TakePhase.paused,
        reason: 'the resumed live edge may not move the journal back');
    expect(afterResume.liveObserved, isTrue);
    expect(afterResume.identityUnproven, isFalse);

    ble.emitSlice(2, fill: 0x22);
    await _until(
      () => c.realtimeState.bytesReceived == 480,
      reason: 'the continued slice is appended',
    );
    await _expectFileLength(
      _export(fileId),
      480,
      reason: 'the continued slice reached disk',
    );
    final bytes = await _export(fileId).readAsBytes();
    expect(bytes.length, 480);
    for (var frame = 0; frame < 3; frame++) {
      final chunk = bytes.sublist(frame * 160, (frame + 1) * 160);
      expect(chunk.first, 0xbc, reason: 'frame $frame has the CELT TOC');
      expect(
        chunk.skip(1).every((value) => value == (frame < 2 ? 0x11 : 0x22)),
        isTrue,
        reason: frame < 2
            ? 'the paused take keeps every byte'
            : 'the continued take appends only its own bytes',
      );
    }

    // A device stop is never an App delete: no frame, candidate or status.
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'the continued take stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('④ a real stop then a new take on the same file id opens fresh',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A is a real App take with a terminal stop.
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    await _until(
      () => _export(fileId).existsSync() && _export(fileId).lengthSync() == 320,
      reason: 'take A wrote two frames',
    );
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    // The device reuses the same file id for a brand-new App take. The old
    // identity is terminal: this must quarantine A's local bytes and start at
    // offset 0, never resume the finished take.
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    final tokenB = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [],
    );
    expect(tokenB, isNot(tokenA));
    expect(c.realtimeState.resumedSession, isFalse,
        reason: 'a finalized take is never appended');
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await _export(fileId).length(), 0);
    expect(
      store.identityForToken(tokenA)!.phase,
      TakePhase.finalized,
      reason: 'the old token stays terminal, not retired into the new take',
    );
    expect(store.identityForToken(tokenB)!.fileId, fileId);

    ble.emitSlice(0, fill: 0x55);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(_export(fileId), 160);
    expect(await quarantined.single.length(), 320);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('⑦b a late inventory after 01 cannot bind the new take pause to A',
      () async {
    final fileA = _newFileId();
    final fileB = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A reports a long duration and ends terminally.
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileA,
      sequences: const [0, 1],
    );
    final pathA = _export(fileA);
    await _until(
      () => pathA.existsSync() && pathA.lengthSync() == 320,
      reason: 'take A wrote two frames',
    );
    await _reportList(c, ble, fileId: fileA, sizeBytes: 320, duration: 120);
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    // Take B starts through the App boundary; its first frame has NOT arrived
    // yet, so B has no announced file of its own. Clear A's staged inventory
    // first: B's start arms an autoRealtime list, and a stale "A is current"
    // page would kick A over the new take.
    ble.deviceInfoRecording = false;
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    expect(await c.startRecord(), isTrue);
    final starting = store.takes
        .where((take) => take.token > 0 && take.phase == TakePhase.starting)
        .toList();
    expect(starting, hasLength(1), reason: 'only take B is starting');
    final tokenB = starting.single.token;
    expect(tokenB, isNot(tokenA));

    // The late status-0 inventory (still naming A) lands *after* 01. The page
    // is injected without its live-start kick (see
    // [_reportLateTransportPage]); that adjacent background-start issue is a
    // separate item.
    await _reportLateTransportPage(
      c,
      ble,
      fileId: fileA,
      sizeBytes: 320,
      duration: 120,
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Pause before any B frame can name B's file. The App-initiated pause is
    // journaled immediately; the device echo is the same pause.
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'take B paused');

    final paused = store.identityForToken(tokenB)!;
    expect(paused.phase, TakePhase.paused);
    expect(
      paused.fileId,
      isNull,
      reason: 'a pause before any B observation must not borrow take A file',
    );
    expect(
      paused.transportDurationMs,
      isNull,
      reason: 'the new take never inherits take A duration',
    );
    expect(
      store.identityForToken(tokenA)!.phase,
      TakePhase.finalized,
      reason: 'the old take stays terminal, not retired',
    );
    expect(_quarantinedFiles(fileB), isEmpty);
    expect(_quarantinedFiles(fileA), isEmpty,
        reason: 'a late list alone must not quarantine the old export');
    expect(await pathA.length(), 320);
    expect(store.latestResumableAppTake(), isNull,
        reason: 'an unbound pause is not resumable');

    // Cleanup: the App stop must still be terminal for B.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
  }, timeout: const Timeout(Duration(seconds: 40)));

  test('② journal-on device take survives a long pause and appends', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, loadPersistedState: true);
    c.setAutoDeleteDeviceRecordings(false);

    // Device key starts; no App 01 and no `_AppTake`.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the device take is live',
    );
    final token = c.realtimeState.takeToken!;
    expect(token, lessThan(0),
        reason: 'device takes use the negative namespace');
    expect(
      c.realtimeState.identityUnproven,
      isFalse,
      reason: 'the live edge proves this take boundary; it is not App ownership',
    );
    expect(
      store.identityForToken(token)?.fileId,
      fileId,
      reason: 'the device take is journaled (journal-on, not the null shortcut)',
    );
    expect(store.identityForToken(token)?.liveObserved, isTrue);
    expect(store.identityForToken(token)?.identityUnproven, isFalse);
    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);

    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);

    // Long device-key pause: the 2 s claim confirmation, then the stream's own
    // 2 s settle removes the sink.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle finalized the sink',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.fileId, fileId);
    expect(paused.transportDurationMs, 40);
    expect(paused.liveObserved, isTrue);
    expect(paused.identityUnproven, isFalse);

    // Continue after the sink is gone. The 1A06 names this exact current
    // transport file; together with the journal's live edge it proves the same
    // take, so the old export is appended (duration is not needed here).
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the continued take is live',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.takeToken, token);
    expect(c.realtimeState.identityUnproven, isFalse);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileId), isEmpty);
    final after = store.identityForToken(token)!;
    expect(after.phase, TakePhase.paused);
    expect(after.liveObserved, isTrue);
    expect(after.identityUnproven, isFalse);

    ble.emitSlice(2, fill: 0x22);
    await _until(() => c.realtimeState.bytesReceived == 480);
    await _expectFileLength(_export(fileId), 480);

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('③ a reused id never inherits the previous take duration from a late '
      'status0 list', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, loadPersistedState: true);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A: App start, two frames, an advisory 120, then a real stop.
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _until(
      () => path.existsSync() && path.lengthSync() == 320,
      reason: 'take A wrote two frames',
    );
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 120);

    // A's stop requests a `status0` inventory. Hold its page so it can only be
    // delivered after take B's `01` — the late-trailer shape that used to
    // re-seed A's 120 into B.
    ble.heldListCaptured = Completer<void>();
    ble.heldListDelivered = Completer<void>();
    ble.holdNextListResponse = true;
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    await _until(
      () => ble.heldListCaptured!.isCompleted,
      timeout: const Duration(seconds: 4),
      reason: 'the status0 inventory was requested',
    );
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);
    expect(store.identityForToken(tokenA)!.transportDurationMs, 120);

    // The held page has not published the id, so B's pre-start inventory does
    // not contain it (this is the late-list shape, not a pre-existing id).
    c.files = [];
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;

    ble.deviceInfoRecording = false;
    expect(await c.startRecord(), isTrue);
    final starting = store.takes
        .where((take) => take.token > 0 && take.phase == TakePhase.starting)
        .toList();
    expect(starting, hasLength(1), reason: 'only take B is starting');
    final tokenB = starting.single.token;
    expect(tokenB, isNot(tokenA));

    // B reuses the same device file id. A's terminal identity makes this a
    // fresh open (quarantine), not an append.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active &&
          c.realtimeState.fileId == fileId &&
          c.realtimeState.takeToken == tokenB,
      timeout: const Duration(seconds: 8),
      reason: 'take B is live on the reused id',
    );
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(c.realtimeState.bytesReceived, 0);
    final firstQuarantine = _quarantinedFiles(fileId);
    expect(firstQuarantine, hasLength(1));
    expect(await firstQuarantine.single.length(), 320);
    ble.emitSlice(0, fill: 0x22);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);

    // Deliver the old status0 page now. Its generation predates B's `01`, so
    // it may neither become B's identity nor supply A's 120.
    ble.releaseHeldListResponse();
    await _until(
      () => ble.heldListDelivered!.isCompleted,
      timeout: const Duration(seconds: 4),
      reason: 'the late status0 page was delivered',
    );
    await Future<void>.delayed(const Duration(milliseconds: 150));

    // B pauses. No B inventory page ever named a duration, so it must stay
    // unknown instead of inheriting A's 120.
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'take B paused');
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the B pause settle finalized the sink',
    );
    final pausedB = store.identityForToken(tokenB)!;
    expect(pausedB.phase, TakePhase.paused);
    expect(pausedB.fileId, fileId);
    expect(
      pausedB.transportDurationMs,
      isNull,
      reason: 'the late A/120 status0 page belongs to the previous take',
    );

    // An explicit resume with B's real duration (2) must append. With the
    // leaked 120 this is a "moved backwards" veto: fresh + quarantine +
    // retired token.
    _stageList(ble, fileId: fileId, sizeBytes: 160, duration: 2);
    await c.resumeRecord();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the explicit resume reopens the reused id',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 160);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileId), hasLength(1),
        reason: 'only take A old bytes are quarantined; B is appended');
    expect(
      store.identityForToken(tokenB)!.transportDurationMs,
      isNot(120),
      reason: 'take B never inherits take A duration',
    );

    ble.emitSlice(1, fill: 0x33);
    await _until(() => c.realtimeState.bytesReceived == 320);
    await _expectFileLength(path, 320);
    expect(await _quarantinedFiles(fileId).single.length(), 320);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('④ a real stop then a new take on the same id opens fresh (journal on)',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, loadPersistedState: true);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A is a real App take with a terminal stop.
    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _until(
      () => path.existsSync() && path.lengthSync() == 320,
      reason: 'take A wrote two frames',
    );
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    final tokenB = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [],
    );
    expect(tokenB, isNot(tokenA));
    expect(c.realtimeState.resumedSession, isFalse,
        reason: 'a finalized take is never appended');
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await path.length(), 0);
    expect(
      store.identityForToken(tokenA)!.phase,
      TakePhase.finalized,
      reason: 'the old token stays terminal, not retired into the new take',
    );
    expect(store.identityForToken(tokenB)!.fileId, fileId);

    ble.emitSlice(0, fill: 0x55);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    expect(await quarantined.single.length(), 320);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('④ a device take real stop then a same-id new device take opens fresh',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Take A is a device-key take that reached live and ends with a real stop.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'device take A is live',
    );
    final tokenA = c.realtimeState.takeToken!;
    expect(tokenA, lessThan(0));
    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);
    final path = _export(fileId);
    await _until(() => path.existsSync() && path.lengthSync() == 320);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);

    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device take A stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final finished = store.identityForToken(tokenA)!;
    expect(finished.phase, TakePhase.finalized);
    expect(finished.liveObserved, isTrue);
    expect(finished.canResume, isFalse);

    // The device reuses the same id for a brand-new device-key take. The old
    // row is terminal, so this must be fresh: old bytes quarantined, offset 0.
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active &&
          c.realtimeState.fileId == fileId &&
          c.realtimeState.takeToken != tokenA,
      timeout: const Duration(seconds: 8),
      reason: 'device take B is live on the reused id',
    );
    final tokenB = c.realtimeState.takeToken!;
    expect(tokenB, lessThan(0));
    expect(tokenB, isNot(tokenA));
    expect(c.realtimeState.resumedSession, isFalse,
        reason: 'a finalized device take is never appended');
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.identityUnproven, isFalse);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    expect(await path.length(), 0);
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    ble.emitSlice(0, fill: 0x55);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    expect(await quarantined.single.length(), 320);

    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('⑤ auto-delete on: a device take done never queues a delete', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    // Exercise the production guard, not the harness default: even with
    // auto-delete enabled a device take has no `_AppTake` delete proof.
    c.setAutoDeleteDeviceRecordings(true);

    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the device take is live',
    );
    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);
    // A complete-looking manifest and local copy: only the missing App take
    // ownership may keep the device file.
    c.files = [_entry(fileId, frames: 2)];
    await _until(() => _export(fileId).lengthSync() == 320);

    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'device-key stop');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 250));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
    expect(await _export(fileId).length(), 320,
        reason: 'the device take file is kept');
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('⑤ an App take pause/resume appends (journal on)', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store, loadPersistedState: true);
    c.setAutoDeleteDeviceRecordings(false);

    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _until(
      () => path.existsSync() && path.lengthSync() == 320,
      reason: 'the App take wrote two frames',
    );

    // App pause: the stream's 2 s settle closes the sink.
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'the App take paused');
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle finalized the sink',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.liveObserved, isTrue,
        reason: 'an App take keeps its live edge across the pause');
    expect(paused.identityUnproven, isFalse);

    // The explicit App resume proves the same take/file and appends.
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 41);
    await c.resumeRecord();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the explicit resume reopens the same file',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(c.realtimeState.identityUnproven, isFalse);
    expect(_quarantinedFiles(fileId), isEmpty);
    expect(
      store.identityForToken(token)!.phase,
      TakePhase.paused,
      reason: 'the resumed live edge keeps the paused high-water mark',
    );
    expect(store.identityForToken(token)!.liveObserved, isTrue);

    ble.emitSlice(2, fill: 0x33);
    await _until(() => c.realtimeState.bytesReceived == 480);
    await _expectFileLength(path, 480);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('① a device take paused before its first live edge quarantines '
      'a same-id export on a long-pause continue', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    var sawLive = false;
    void onChange() {
      if (c.realtimeState.active && c.realtimeState.fileId == fileId) {
        sawLive = true;
      }
    }
    c.addListener(onChange);
    addTearDown(() => c.removeListener(onChange));

    // Hold the 1A/07 head write: the sink may already be open, but the session
    // never publishes `live` — the file-key/session latency window.
    ble.blockStartFor(fileId);
    ble.emitRecordStatus(fileId);
    await _until(
      () => store.identityForFile(fileId)?.phase == TakePhase.starting,
      reason: 'the device take is journaled as starting',
    );
    final starting = store.identityForFile(fileId)!;
    expect(starting.owner, TakeOwner.device);
    expect(starting.token, lessThan(0));
    expect(
      starting.liveObserved,
      isFalse,
      reason: 'the held 1A/07 never reached a live edge',
    );
    // Captured now, asserted after the append checks: the append is the
    // user-visible regression, so a pre-fix run must fail there first.
    final startingUnproven = starting.identityUnproven;
    final token = starting.token;
    expect(c.realtimeState.active, isFalse,
        reason: 'the held 1A/07 keeps the take out of live');

    // Device-key pause before the first live edge. The non-App claim confirms
    // after 2 s of silence; the stream's own 2 s settle then drops the sink.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the 2 s pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle dropped the sink',
    );
    expect(
      sawLive,
      isFalse,
      reason: 'the take never went live before the pause',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.fileId, fileId);
    expect(
      paused.liveObserved,
      isFalse,
      reason: 'a pause before the first live edge cannot claim a live edge',
    );
    final pausedUnproven = paused.identityUnproven;

    // An older export for the same id already exists (an earlier process, or a
    // backlog pull). It cannot belong to this take; the continue must
    // quarantine it instead of appending to it.
    final path = _export(fileId);
    await path.parent.create(recursive: true);
    await path.writeAsBytes(Uint8List.fromList(List<int>.filled(320, 0x33)));
    ble.releaseStartFor(fileId);
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // Long-pause continue: the sink is gone and the journal identity is
    // paused/unproven, so this must open fresh.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the continued take is live',
    );
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.identityUnproven, isTrue);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(await path.length(), 0, reason: 'the fresh export starts empty');
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    final oldBytes = await quarantined.single.readAsBytes();
    expect(oldBytes.length, 320);
    expect(
      oldBytes.every((value) => value == 0x33),
      isTrue,
      reason: 'every old byte is preserved in quarantine',
    );
    expect(
      startingUnproven,
      isFalse,
      reason: 'the starting row proves its own fresh boundary; it is not App '
          'ownership proof',
    );
    expect(
      pausedUnproven,
      isTrue,
      reason: 'a device take that never went live proves nothing',
    );

    // The paused/unproven high-water mark is sticky even after the fresh live
    // edge; a later cold resume must not offer this token.
    final after = store.identityForToken(token)!;
    expect(after.phase, TakePhase.paused);
    expect(
      after.liveObserved,
      isFalse,
      reason: 'the rejected fresh live edge may not set liveObserved',
    );
    expect(after.identityUnproven, isTrue);
    expect(after.canResume, isFalse);

    ble.emitSlice(0, fill: 0x22);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    final newBytes = await path.readAsBytes();
    expect(newBytes.first, 0xbc);
    expect(newBytes.skip(1).every((value) => value == 0x22), isTrue);
    expect(await quarantined.single.length(), 320,
        reason: 'the fresh append never touches the quarantined bytes');

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('② a device take paused before its first live edge still fails '
      'closed when the continue arrives before the 2 s settle', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    ble.blockStartFor(fileId);
    ble.emitRecordStatus(fileId);
    await _until(
      () => store.identityForFile(fileId)?.phase == TakePhase.starting,
      reason: 'the device take is journaled as starting',
    );
    final token = store.identityForFile(fileId)!.token;
    expect(token, lessThan(0));
    expect(c.realtimeState.active, isFalse);

    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the 2 s pause claim is confirmed',
    );
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'a pause confirmed while the start is still held is not live',
    );

    // The same-id export exists before the continue; nothing has written it.
    final path = _export(fileId);
    await path.parent.create(recursive: true);
    await path.writeAsBytes(Uint8List.fromList(List<int>.filled(320, 0x11)));

    // A "short" pause in wall-clock terms: the continue arrives before the
    // stream's 2 s settle. The 1A/07 write is still held, so there is no
    // in-process live sink to prove the take; per the final design only
    // `inProcessLive` may append a device take.
    ble.emitRecordStatus(fileId);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(
      c.realtimeState.active,
      isFalse,
      reason: 'the held start cannot go live before it is released',
    );

    // The settle still runs. The queued continue must not append the old
    // export while the sink closes.
    await _until(
      () => c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle dropped the pending sink',
    );
    expect(c.realtimeState.bytesReceived, 0);
    expect(await path.length(), 320,
        reason: 'the old export is neither appended nor quarantined yet');

    // Releasing the held start lets the queued continue open. With no live
    // sink and an unproven paused identity this is a fresh + quarantine open.
    ble.releaseStartFor(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the continued take is live',
    );
    expect(c.realtimeState.resumedSession, isFalse,
        reason: 'the short pause has no in-process live proof');
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.identityUnproven, isTrue);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    expect(await path.length(), 0);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 320);
    final after = store.identityForToken(token)!;
    expect(after.phase, TakePhase.paused);
    expect(after.identityUnproven, isTrue);

    ble.emitSlice(0, fill: 0x33);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    expect(await quarantined.single.length(), 320);

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('③ an App take appends across a device-key short pause and an '
      'explicit long-pause resume; a real stop then opens fresh', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    final tokenA = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    final path = _export(fileId);
    await _until(() => path.existsSync() && path.lengthSync() == 320);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);

    // Short pause: the device claim confirms after 2 s but the stream's sink
    // is still open. A continue before the settle is an in-process resume.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    expect(c.realtimeState.active, isTrue,
        reason: 'the 2 s settle has not run yet');
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.recording && !c.recordingPaused,
      reason: 'the device-key continue is applied',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(c.realtimeState.active, isTrue);
    expect(c.realtimeState.finalizeReason, isNull,
        reason: 'the short-pause settle was disarmed by the same live sink');
    expect(c.realtimeState.resumedSession, isFalse,
        reason: 'the same still-open sink is not a reopened session');
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.takeToken, tokenA);
    expect(_quarantinedFiles(fileId), isEmpty);

    ble.emitSlice(2, fill: 0x44);
    await _until(() => c.realtimeState.bytesReceived == 480);
    await _expectFileLength(path, 480);

    // Long pause: the settle closes the sink. An explicit App resume is the
    // App-take policy branch and must still append.
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(() => c.recordingPaused, reason: 'the App pause is applied');
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the sink',
    );
    final paused = store.identityForToken(tokenA)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.liveObserved, isTrue);
    expect(paused.identityUnproven, isFalse,
        reason: 'an App take is not forced unproven by the pre-live pause rule');

    _stageList(ble, fileId: fileId, sizeBytes: 480, duration: 42);
    await c.resumeRecord();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the explicit App resume reopens the same file',
    );
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 480);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileId), isEmpty);
    expect(store.identityForToken(tokenA)!.phase, TakePhase.paused);

    ble.emitSlice(3, fill: 0x55);
    await _until(() => c.realtimeState.bytesReceived == 640);
    await _expectFileLength(path, 640);

    // Real stop: the take is terminal. A new take on the same id must open
    // fresh (old bytes quarantined), never resume the finished take.
    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'the App stop is confirmed');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active, reason: 'take A finalized');
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    c.files = [];
    ble.listEntries = <int, int>{};
    ble.listCurrentFileId = null;
    ble.listCurrentDuration = null;
    final tokenB = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [],
    );
    expect(tokenB, isNot(tokenA));
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 0);
    expect(c.realtimeState.quarantinedPath, isNotNull);
    final quarantined = _quarantinedFiles(fileId);
    expect(quarantined, hasLength(1));
    expect(await quarantined.single.length(), 640);
    expect(await path.length(), 0);
    expect(store.identityForToken(tokenA)!.phase, TakePhase.finalized);

    ble.emitSlice(0, fill: 0x66);
    await _until(() => c.realtimeState.bytesReceived == 160);
    await _expectFileLength(path, 160);
    expect(await quarantined.single.length(), 640);

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty,
        reason: 'auto-delete is off; nothing here may queue a delete');
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 75)));

  test('④ an explicit resume of a proven device take is refused and the '
      'paused take stays device-owned', () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Device key starts and streams two frames; the App never sends 01.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the device take is live',
    );
    final token = c.realtimeState.takeToken!;
    expect(token, lessThan(0));
    expect(c.realtimeState.identityUnproven, isFalse);
    ble.emitSlice(0, fill: 0x11);
    ble.emitSlice(1, fill: 0x11);
    await _until(() => c.realtimeState.bytesReceived == 320);
    final path = _export(fileId);
    await _until(() => path.existsSync() && path.lengthSync() == 320);
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);

    // Long pause: claim confirmation + sink settle. The device identity keeps
    // its live edge but is still not App ownership.
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the device pause claim is confirmed',
    );
    await _until(
      () => !c.realtimeState.active &&
          c.realtimeState.finalizeReason == 'recording_paused',
      timeout: const Duration(seconds: 8),
      reason: 'the pause settle finalized the sink',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.liveObserved, isTrue);
    expect(paused.identityUnproven, isFalse);
    expect(c.isDeviceButtonTake, isTrue);
    expect(c.canControlActiveTake, isFalse);
    expect(c.canResumeRecording, isFalse);
    expect(c.canPauseRecording, isFalse);
    expect(c.canStopRecording, isFalse);

    // The user presses "继续" in the App. The take is device-owned and
    // read-only: nothing is sent, the paused take and its file stay as they
    // are, and no later path may append to or delete the device file.
    ble.writes.clear();
    _stageList(ble, fileId: fileId, sizeBytes: 320, duration: 41);
    await c.resumeRecord();
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(
      ble.startCount,
      0,
      reason: 'no 0x18/82 01 may be written for a device-button take',
    );
    expect(c.errorMessage, '本次录音由设备按键发起，请在录音豆上操作');
    expect(c.recording, isFalse);
    expect(c.recordingPaused, isTrue);
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.resumedSession, isFalse);
    expect(c.realtimeState.bytesReceived, 320);
    expect(c.realtimeState.takeToken, token,
        reason: 'the device token is kept, never upgraded to App ownership');
    await _expectFileLength(path, 320);
    expect(_quarantinedFiles(fileId), isEmpty);
    final after = store.identityForToken(token)!;
    expect(after.phase, TakePhase.paused);
    expect(after.liveObserved, isTrue);
    expect(after.identityUnproven, isFalse);
    expect(after.canResume, isFalse);

    // An explicit stop from the App is refused too: zero control frames and
    // the paused take keeps its file and its identity.
    ble.writes.clear();
    await c.stopRecord();
    expect(
      ble.writes.where((f) => _isCmd(f, RxCmd.audioType, RxCmd.audioControlId)),
      isEmpty,
      reason: 'no 0x18/0x82 frame may be written for a device-button take',
    );
    expect(c.recordingPaused, isTrue);
    final afterStop = store.identityForToken(token)!;
    expect(afterStop.phase, TakePhase.paused);
    expect(afterStop.liveObserved, isTrue);

    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 60)));

  test('① a 1A06 device take keeps its own identity and duration',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // Device key start with a file id (1A06) — the path the cold-start arm
    // must not touch. The device token is negative and owns exactly this id.
    ble.emitRecordStatus(fileId);
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the 1A06 device take is live',
    );
    final token = c.realtimeState.takeToken!;
    expect(token, lessThan(0), reason: 'device takes use the negative namespace');
    final live = store.identityForToken(token)!;
    expect(live.owner, TakeOwner.device);
    expect(live.fileId, fileId);
    expect(live.phase, TakePhase.live);
    expect(live.liveObserved, isTrue);
    expect(live.transportDurationMs, isNull,
        reason: 'no inventory observation yet');

    ble.emitSlice(0);
    ble.emitSlice(1);
    await _until(() => c.realtimeState.bytesReceived == 320);

    // The inventory supplies this take's own advisory duration. It must land
    // on the same token/file and must not mint a second device identity.
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    ble.emitSlice(2);
    await _until(() => c.realtimeState.bytesReceived == 480);
    final observed = store.identityForToken(token)!;
    expect(observed.fileId, fileId);
    expect(observed.owner, TakeOwner.device);
    expect(observed.phase, TakePhase.live);
    expect(observed.transportDurationMs, 40);
    expect(
      store.takes.where((take) => take.owner == TakeOwner.device),
      hasLength(1),
      reason: 'the arm/trailer path never mints an extra device take',
    );
    expect(c.realtimeState.takeToken, token);
    await _expectFileLength(_export(fileId), 480);

    // A real device stop is terminal for this very token; auto-delete is off.
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'the device take stopped');
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(store.identityForToken(token)!.phase, TakePhase.finalized);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
    expect(c.deviceDeleteStatusForFileId(fileId), isNull);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('③ a stopped device cold take never consumes an old inventory kick',
      () async {
    final oldFile = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    // A device-key start without a file id mints the device token and arms
    // exactly its autoRealtime inventory. Hold that page so it arrives only
    // after the take has already stopped.
    _stageList(ble, fileId: oldFile, sizeBytes: 320, duration: 120);
    ble.holdNextListResponse = true;
    ble.heldListCaptured = Completer<void>();
    ble.heldListDelivered = Completer<void>();
    ble.emitStatus(1);
    await _until(
      () => ble.heldListCaptured?.isCompleted ?? false,
      timeout: const Duration(seconds: 8),
      reason: 'the cold-start autoRealtime page is captured',
    );
    final deviceTakes =
        store.takes.where((take) => take.owner == TakeOwner.device).toList();
    expect(deviceTakes, hasLength(1));
    final token = deviceTakes.single.token;
    expect(token, lessThan(0));
    expect(deviceTakes.single.fileId, isNull);
    expect(deviceTakes.single.phase, TakePhase.starting);
    expect(c.realtimeState.active, isFalse,
        reason: 'nothing is live before the inventory page is applied');

    // Device-key stop before any live edge. The take ends terminally and the
    // one-shot cold arm must not survive it.
    ble.emitStatus(0);
    await _until(() => !c.recording, reason: 'the cold take stopped');
    // Keep the device-info recording bit stale so the list kick path is
    // actually evaluable; without it the page would be dropped earlier for a
    // different (unrelated) reason.
    c.info = DeviceInfoModel(recording: true, recordingKnown: true);
    ble.releaseHeldListResponse();
    await _until(
      () => ble.heldListDelivered?.isCompleted ?? false,
      timeout: const Duration(seconds: 8),
      reason: 'the held old page is delivered after the stop',
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));

    // The old page names the stopped take's file, but it was requested by
    // that take: it can supply neither this take's identity nor a live start.
    expect(c.realtimeState.active, isFalse,
        reason: 'a page from a stopped take never opens a live session');
    expect(c.realtimeState.fileId, isNull);
    expect(_export(oldFile).existsSync(), isFalse,
        reason: 'no local export is opened for the stale old file');
    expect(ble.startCount, 0);
    expect(store.identityForToken(token)!.phase, TakePhase.finalized);
    expect(store.identityForToken(token)!.fileId, isNull);

    // A normal post-stop refresh naming the same old transport is equally
    // stale: only an armed autoRealtime generation may supply the first file.
    await c.refreshDeviceFiles();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(c.realtimeState.active, isFalse);
    expect(c.realtimeState.fileId, isNull);
    expect(_export(oldFile).existsSync(), isFalse);
    expect(ble.startCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));

  test('②/④ an App take keeps identity/duration and appends on resume',
      () async {
    final fileId = _newFileId();
    final store = _newStore();
    await store.load();
    final ble = _FakeBle();
    final c = _controller(ble, store);
    c.setAutoDeleteDeviceRecordings(false);

    final token = await _beginAppTake(
      c,
      ble,
      fileId: fileId,
      sequences: const [0, 1],
    );
    expect(token, greaterThan(0), reason: 'App takes use the positive namespace');
    final live = store.identityForToken(token)!;
    expect(live.owner, TakeOwner.app);
    expect(live.fileId, fileId);
    expect(live.phase, TakePhase.live);
    expect(live.liveObserved, isTrue);
    expect(live.identityUnproven, isFalse);
    expect(live.transportDurationMs, isNull,
        reason: 'no inventory observation yet');

    // The independent device-take fields must not disturb App identity/duration: the
    // page updates this same token and file, nothing else.
    await _reportList(c, ble, fileId: fileId, sizeBytes: 320, duration: 40);
    ble.emitSlice(2);
    await _until(() => c.realtimeState.bytesReceived == 480);
    final observed = store.identityForToken(token)!;
    expect(observed.token, token);
    expect(observed.fileId, fileId);
    expect(observed.owner, TakeOwner.app);
    expect(observed.phase, TakePhase.live);
    expect(observed.transportDurationMs, 40);

    // App pause → the paused identity keeps its own file and duration and is
    // resumable.
    await c.pauseRecord();
    ble.emitStatus(2);
    await _until(
      () => c.recordingPaused,
      timeout: const Duration(seconds: 8),
      reason: 'the App take paused',
    );
    await _until(
      () => !c.realtimeState.active,
      timeout: const Duration(seconds: 8),
      reason: 'the long pause finalized the sink',
    );
    final paused = store.identityForToken(token)!;
    expect(paused.phase, TakePhase.paused);
    expect(paused.fileId, fileId);
    expect(paused.transportDurationMs, 40);
    expect(paused.liveObserved, isTrue);
    expect(paused.identityUnproven, isFalse);
    expect(paused.canResume, isTrue);

    // Explicit App resume: the same token/file, appending to the export. The
    // duration grew 40 → 41, the normal pause/resume shape.
    _stageList(ble, fileId: fileId, sizeBytes: 480, duration: 41);
    await c.resumeRecord();
    await _until(
      () => c.realtimeState.active && c.realtimeState.fileId == fileId,
      timeout: const Duration(seconds: 8),
      reason: 'the explicit resume reopens the same file',
    );
    expect(c.realtimeState.takeToken, token);
    expect(c.realtimeState.resumedSession, isTrue);
    expect(c.realtimeState.bytesReceived, 480);
    expect(c.realtimeState.quarantinedPath, isNull);
    expect(_quarantinedFiles(fileId), isEmpty);
    final afterResume = store.identityForToken(token)!;
    expect(afterResume.phase, TakePhase.paused,
        reason: 'the resumed live edge keeps the paused high-water mark');
    expect(afterResume.fileId, fileId);
    expect(afterResume.owner, TakeOwner.app);

    ble.emitSlice(3, fill: 0x55);
    await _until(() => c.realtimeState.bytesReceived == 640);
    final resumed = store.identityForToken(token)!;
    expect(resumed.fileId, fileId);
    expect(
      resumed.transportDurationMs,
      40,
      reason: 'the paused high-water row keeps its own last observation; the '
          'resumed 41 is not written as a live phase and never becomes A 120',
    );
    expect(resumed.phase, TakePhase.paused);
    await _expectFileLength(
      _export(fileId),
      640,
      reason: 'the resumed slice reached disk',
    );
    final bytes = await _export(fileId).readAsBytes();
    expect(bytes.length, 640);
    expect(bytes[0], 0xbc);
    expect(bytes.sublist(480).first, 0xbc,
        reason: 'the resumed slice starts a fresh frame at the append point');
    expect(
      bytes.sublist(480).skip(1).every((value) => value == 0x55),
      isTrue,
      reason: 'the resumed slice is appended, never quarantined/fresh',
    );

    await c.stopRecord();
    ble.emitStatus(0);
    await _until(() => !c.recording);
    ble.emitFileDone();
    await _until(() => !c.realtimeState.active);
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(store.identityForToken(token)!.phase, TakePhase.finalized);
    expect(ble.deleteFrames, isEmpty);
    expect(c.pendingDeviceDeleteCount, 0);
  }, timeout: const Timeout(Duration(seconds: 45)));
}
